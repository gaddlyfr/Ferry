import Foundation

/// Sparowane urządzenie (zapisane po udanym parowaniu).
struct PairedPeer: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var platform: String
    /// Klucz z parowania (32 bajty).
    var key: Data
    /// Ostatni znany adres — do połączenia, gdy rozgłoszenia nie docierają.
    var lastHost: String?
    var lastPort: UInt16?
    var pairedAt: Date = Date()
    /// Stały adres wpisany ręcznie (np. Tailscale/VPN) — rozgłoszenia z sieci lokalnej go nie nadpisują.
    var manualHost: String?
    var manualPort: UInt16?
    /// Grupy, w których ten komputer jest razem z nami (PROTOCOL 9). nil = żadnej (zapis sprzed 1.8).
    var groups: [String]?
    /// Sparowany przez dołączenie do grupy (nie przez kod) — przy wyjściu ze wszystkich jego grup zapominany.
    var viaGroup: Bool?

    var groupIDs: [String] { groups ?? [] }

    /// Niesparowane urządzenie, do którego wysyłamy jako gość (pusty klucz, PROTOCOL 7.4).
    static func guest(id: String, name: String, platform: String) -> PairedPeer {
        PairedPeer(id: id, name: name, platform: platform, key: Data())
    }

    var isGuest: Bool { key.isEmpty }
}

/// Sparowane urządzenia w `~/Library/Application Support/Ferry/peers.json` (prawa 0600).
///
/// Nie w pęku kluczy: przy podpisie ad hoc macOS pytałby o dostęp po każdej aktualizacji aplikacji.
/// Bezpieczny do użycia z wielu wątków (sieć czyta klucze poza wątkiem głównym).
final class PeerStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var peers: [String: PairedPeer] = [:]

    init(directory: URL) {
        url = directory.appending(path: "peers.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder.ferry.decode([PairedPeer].self, from: data) {
            peers = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        }
    }

    var all: [PairedPeer] {
        lock.lock()
        defer { lock.unlock() }
        return peers.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func peer(_ id: String) -> PairedPeer? {
        lock.lock()
        defer { lock.unlock() }
        return peers[id]
    }

    func key(for id: String) -> Data? { peer(id)?.key }

    func save(_ peer: PairedPeer) {
        lock.lock()
        peers[peer.id] = peer
        lock.unlock()
        persist()
    }

    /// Aktualizuje nazwę i adres, jeśli urządzenie jest sparowane (bez zmiany klucza).
    func touch(id: String, name: String?, host: String?, port: UInt16?) {
        lock.lock()
        guard var peer = peers[id] else { lock.unlock(); return }
        var changed = false
        if let name, !name.isEmpty, name != peer.name { peer.name = name; changed = true }
        if let host, host != peer.lastHost { peer.lastHost = host; changed = true }
        if let port, port != peer.lastPort { peer.lastPort = port; changed = true }
        peers[id] = peer
        lock.unlock()
        if changed { persist() }
    }

    /// Ustawia albo czyści (nil) stały adres urządzenia.
    func setManual(id: String, host: String?, port: UInt16?) {
        lock.lock()
        guard var peer = peers[id] else { lock.unlock(); return }
        peer.manualHost = host
        peer.manualPort = host == nil ? nil : port
        peers[id] = peer
        lock.unlock()
        persist()
    }

    /// Dopisuje albo usuwa grupę u sparowanego komputera.
    func setGroup(_ group: String, member: Bool, for id: String) {
        lock.lock()
        guard var peer = peers[id], peer.groupIDs.contains(group) != member else { lock.unlock(); return }
        var list = peer.groupIDs
        if member { list.append(group) } else { list.removeAll { $0 == group } }
        peer.groups = list.isEmpty ? nil : list.sorted()
        peers[id] = peer
        lock.unlock()
        persist()
    }

    func remove(_ id: String) {
        lock.lock()
        peers[id] = nil
        lock.unlock()
        persist()
    }

    private func persist() {
        lock.lock()
        let list = Array(peers.values)
        lock.unlock()
        guard let data = try? JSONEncoder.ferry.encode(list) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension JSONEncoder {
    static let ferry: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let ferry: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
