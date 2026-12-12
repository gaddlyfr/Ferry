import Foundation

/// Plik w folderze synchronizowanym (PROTOCOL 6.3).
struct SyncEntry: Equatable, Sendable {
    var path: String
    var size: Int64
    /// Sekundy od 1970.
    var mtime: Double
    var sha256: String

    var json: [String: Any] { ["path": path, "size": size, "mtime": mtime, "sha256": sha256] }

    init(path: String, size: Int64, mtime: Double, sha256: String) {
        self.path = path
        self.size = size
        self.mtime = mtime
        self.sha256 = sha256
    }

    init?(json: [String: Any]) {
        guard let path = json["path"] as? String, let hash = json["sha256"] as? String,
              let size = (json["size"] as? NSNumber)?.int64Value else { return nil }
        self.init(path: path, size: size, mtime: (json["mtime"] as? NSNumber)?.doubleValue ?? 0, sha256: hash.lowercased())
    }
}

enum SyncAction: Hashable, Sendable {
    case pull(String)
    case push(String)
    case deleteLocal(String)
    case deleteRemote(String)
    /// Obie strony zmieniły plik: lokalny zostaje jako kopia konfliktu (i jest wysyłany), zdalny jest pobierany.
    case conflict(String)

    var path: String {
        switch self {
        case let .pull(p), let .push(p), let .deleteLocal(p), let .deleteRemote(p), let .conflict(p): p
        }
    }
}

/// Porównanie trzech stanów: lokalny (L), zdalny (R) i baza po ostatniej synchronizacji (B) — PROTOCOL 6.3.
enum SyncPlanner {
    static func plan(local: [String: String], remote: [String: String], base: [String: String]) -> [SyncAction] {
        var actions: [SyncAction] = []
        for path in Set(local.keys).union(remote.keys).sorted() {
            let l = local[path], r = remote[path], b = base[path]
            switch (l, r) {
            case let (l?, r?) where l == r:
                continue
            case let (l?, nil):
                actions.append(l == b ? .deleteLocal(path) : .push(path))
            case let (nil, r?):
                actions.append(r == b ? .deleteRemote(path) : .pull(path))
            case let (l?, r?):
                if l == b { actions.append(.pull(path)) } else if r == b { actions.append(.push(path)) } else { actions.append(.conflict(path)) }
            case (nil, nil):
                continue
            }
        }
        return actions
    }

    /// Bez zmian dotyczących plików pominiętych przy skanowaniu (nieczytelne pliki, foldery z „/” na końcu) — po obu stronach.
    static func withoutSkipped(_ actions: [SyncAction], skipped: Set<String>) -> [SyncAction] {
        guard !skipped.isEmpty else { return actions }
        let folders = skipped.filter { $0.hasSuffix("/") }
        return actions.filter { action in
            !skipped.contains(action.path) && !folders.contains { action.path.hasPrefix($0) }
        }
    }

    /// Nowa baza z zachowaniem wpisów plików pominiętych w tej rundzie (wrócą do porównania, gdy będą czytelne).
    static func base(local: [String: String], remote: [String: String], previous: [String: String], skipped: Set<String>) -> [String: String] {
        var result = base(local: local, remote: remote)
        guard !skipped.isEmpty else { return result }
        let folders = skipped.filter { $0.hasSuffix("/") }
        for (path, hash) in previous where result[path] == nil && (skipped.contains(path) || folders.contains { path.hasPrefix($0) }) {
            result[path] = hash
        }
        return result
    }

    /// Od tylu plików w bazie pusty folder po jednej stronie traktujemy jako zniknięty folder, nie celowe usunięcie.
    static let vanishedFolderMinimum = 5

    /// Zabezpieczenie przed utratą danych: folder po jednej stronie jest pusty, choć po ostatniej synchronizacji było w nim
    /// wiele plików (przeniesiony, usunięty, odłączony dysk, nieudany odczyt) — wtedy nie usuwamy wszystkiego po drugiej
    /// stronie, tylko przywracamy pliki do pustego folderu.
    static func protectVanishedFolder(_ actions: [SyncAction], local: [String: String], remote: [String: String],
                                      base: [String: String]) -> [SyncAction] {
        guard base.count >= vanishedFolderMinimum else { return actions }
        let localGone = local.isEmpty, remoteGone = remote.isEmpty
        guard localGone || remoteGone else { return actions }
        return actions.map {
            switch $0 {
            case let .deleteRemote(path) where localGone: .pull(path)
            case let .deleteLocal(path) where remoteGone: .push(path)
            default: $0
            }
        }
    }

    /// Zmiany, które nadpisują albo usuwają plik po tej stronie („Pytaj przed zmianą plików w Ferry Sync”).
    static func risky(_ actions: [SyncAction], local: Set<String>) -> [SyncAction] {
        actions.filter {
            switch $0 {
            case let .pull(path): local.contains(path)
            case .deleteLocal: true
            default: false
            }
        }
    }

    /// Odmowa: mój plik zostaje i idzie na drugą stronę (zamiast nadpisania / usunięcia u mnie).
    static func keepLocal(_ actions: [SyncAction], local: Set<String>) -> [SyncAction] {
        actions.map {
            switch $0 {
            case let .pull(path) where local.contains(path): .push(path)
            case let .deleteLocal(path): .push(path)
            default: $0
            }
        }
    }

    /// Nowa baza: ścieżki, które po synchronizacji są takie same po obu stronach.
    static func base(local: [String: String], remote: [String: String]) -> [String: String] {
        local.filter { remote[$0.key] == $0.value }
    }

    /// „raport.pdf” → „raport (konflikt PC).pdf”.
    static func conflictName(_ path: String, device: String) -> String {
        var parts = path.split(separator: "/").map(String.init)
        let (stem, ext) = FileNames.split(parts.removeLast())
        let safe = FileNames.sanitize(device).replacingOccurrences(of: "/", with: " ")
        parts.append("\(stem) (konflikt \(safe))\(ext)")
        return parts.joined(separator: "/")
    }
}
