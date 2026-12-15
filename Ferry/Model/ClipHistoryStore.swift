import Foundation

/// Historia schowka na dysku (opcja „Pamiętaj historię schowka”): tylko tekst i tekst sformatowany, bez obrazków,
/// w `~/Library/Application Support/Ferry/clipboard-history.json` z prawami 0600.
struct ClipHistoryStore {
    let file: URL

    init(directory: URL) {
        file = directory.appending(path: "clipboard-history.json")
    }

    private struct Entry: Codable {
        var text: String
        var rtf: Data?
        var html: String?
        var from: String?
        var date: Date
    }

    func load() -> [ClipItem] {
        guard let data = try? Data(contentsOf: file), let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.map { entry in
            let content: ClipboardContent = entry.rtf == nil && entry.html == nil
                ? .text(entry.text) : .rich(RichText(text: entry.text, rtf: entry.rtf, html: entry.html))
            return ClipItem(content: content, from: entry.from, date: entry.date)
        }
    }

    func save(_ items: [ClipItem]) {
        let entries: [Entry] = items.compactMap { item in
            switch item.content {
            case let .text(text): Entry(text: text, from: item.from, date: item.date)
            case let .rich(rich): Entry(text: rich.text, rtf: rich.rtf, html: rich.html, from: item.from, date: item.date)
            case .image: nil
            }
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: file)
    }
}
