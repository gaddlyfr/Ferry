import Foundation

/// Grupa połączeń (PROTOCOL 9): kto zna PIN, dołącza i paruje się ze wszystkimi członkami.
struct FerryGroup: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var pin: String
    var createdAt = Date()
    /// Błędne PIN-y (przychodzące i nasze); od `FerryGroup.maxFailures` grupa jest zablokowana do „Odblokuj”.
    var failures = 0

    static let maxFailures = 10
    static let maxNameLength = 40

    var locked: Bool { failures >= Self.maxFailures }

    static func cleanName(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isNewline }.prefix(maxNameLength))
    }
}

/// Grupy w `~/Library/Application Support/Ferry/groups.json` (prawa 0600 — są w nich PIN-y).
/// Bezpieczny do użycia z wielu wątków (sieć sprawdza PIN poza wątkiem głównym).
final class GroupStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var groups: [String: FerryGroup] = [:]

    init(directory: URL) {
        url = directory.appending(path: "groups.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder.ferry.decode([FerryGroup].self, from: data) {
            groups = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        }
    }

    var all: [FerryGroup] {
        lock.withLock { Array(groups.values) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func group(_ id: String) -> FerryGroup? { lock.withLock { groups[id] } }

    func save(_ group: FerryGroup) {
        lock.withLock { groups[group.id] = group }
        persist()
    }

    func remove(_ id: String) {
        lock.withLock { groups[id] = nil }
        persist()
    }

    /// Błędny PIN w tej grupie; zwraca, czy grupa jest teraz zablokowana.
    @discardableResult
    func noteFailure(_ id: String) -> Bool {
        let locked: Bool = lock.withLock {
            guard var group = groups[id] else { return false }
            group.failures += 1
            groups[id] = group
            return group.locked
        }
        persist()
        return locked
    }

    func unlock(_ id: String) {
        lock.withLock { groups[id]?.failures = 0 }
        persist()
    }

    private func persist() {
        let list = lock.withLock { Array(groups.values) }
        guard let data = try? JSONEncoder.ferry.encode(list) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
