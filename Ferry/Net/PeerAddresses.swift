import Foundation

/// Dlaczego nie udało się nawiązać połączenia (do komunikatu, co sprawdzić).
enum ConnectFailure: String, Sendable {
    /// Komputer odpowiada, ale odrzuca połączenie (Ferry zamknięty albo zapora).
    case refused
    /// Brak odpowiedzi (izolacja klientów w Wi-Fi, zapora, inna sieć).
    case timeout
    /// Brak trasy (inna podsieć, rozłączony VPN).
    case noRoute
    /// macOS blokuje Ferry dostęp do sieci lokalnej (Prywatność → Sieć lokalna).
    case localNetworkDenied
    case other

    var advice: String {
        switch self {
        case .refused: String(localized: "Komputer odrzuca połączenie — Ferry jest tam zamknięty albo blokuje go zapora (na Windows: Zapora Windows → zezwól Ferry).")
        case .timeout: String(localized: "Brak odpowiedzi — sieć może izolować urządzenia (Wi-Fi dla gości, sieć szkolna), blokuje zapora albo komputery są w różnych sieciach. Spróbuj „Połącz po adresie IP” albo Tailscale.")
        case .noRoute: String(localized: "Brak trasy do komputera — jest w innej sieci albo VPN (np. Tailscale) jest rozłączony.")
        case .localNetworkDenied: String(localized: "macOS blokuje Ferry dostęp do sieci lokalnej — włącz Ferry w Ustawieniach systemowych → Prywatność i ochrona → Sieć lokalna.")
        case .other: String(localized: "Nie można połączyć się z urządzeniem. Sprawdź, czy oba komputery są w tej samej sieci.")
        }
    }
}

/// Znane adresy sparowanych komputerów ze wszystkich źródeł — do odzyskania łączności po zmianie IP, przy kilku
/// interfejsach albo gdy rozgłoszenia nie docierają. Każdy adres jest potwierdzany uzgadnianiem z kluczem parowania
/// (w `FerryNode.openSession`), więc obce urządzenie pod starym adresem nie zostanie użyte.
final class PeerAddresses: @unchecked Sendable {
    struct Address: Hashable, Sendable {
        let host: String
        let port: UInt16
    }

    enum Source: Int, Comparable, Sendable {
        /// Udane połączenie (najpewniejsze).
        case success = 0
        /// Rozgłoszenie w sieci (może przychodzić z kilku interfejsów).
        case beacon = 1
        /// Połączenie przychodzące od tego komputera (adres nadawcy, port z innych źródeł).
        case incoming = 2
        /// Wpisany ręcznie / ostatnio zapisany.
        case manual = 3
        case last = 4

        static func < (a: Source, b: Source) -> Bool { a.rawValue < b.rawValue }
    }

    private struct Entry {
        var source: Source
        var seen: Date
        var failedAt: Date?
    }

    /// Adres świeży tyle czasu; nieudana próba odsuwa go na koniec na tyle.
    static let freshness: TimeInterval = 120
    static let failurePenalty: TimeInterval = 30
    static let maxCandidates = 6

    private let lock = NSLock()
    private var entries: [String: [Address: Entry]] = [:]
    /// Ostatnie udane połączenie i ostatnia sytuacja „żaden adres nie działa”.
    private var lastSuccess: [String: Date] = [:]
    private var lastAllFailed: [String: Date] = [:]
    private var lastReason: [String: ConnectFailure] = [:]

    func note(_ peerID: String, host: String, port: UInt16, source: Source, at date: Date = Date()) {
        guard !host.isEmpty else { return }
        lock.withLock {
            let address = Address(host: host, port: port)
            var entry = entries[peerID]?[address] ?? Entry(source: source, seen: date)
            entry.source = min(entry.source, source)
            entry.seen = max(entry.seen, date)
            if source == .success {
                entry.failedAt = nil
                entry.source = .success
                lastSuccess[peerID] = date
                lastAllFailed[peerID] = nil
                lastReason[peerID] = nil
            }
            entries[peerID, default: [:]][address] = entry
        }
    }

    func noteFailure(_ peerID: String, host: String, port: UInt16, reason: ConnectFailure? = nil, at date: Date = Date()) {
        lock.withLock {
            if let reason { lastReason[peerID] = reason }
            let address = Address(host: host, port: port)
            guard var entry = entries[peerID]?[address] else {
                entries[peerID, default: [:]][address] = Entry(source: .last, seen: .distantPast, failedAt: date)
                return
            }
            entry.failedAt = date
            // Adres, który przestał działać, nie jest już „sprawdzony”.
            if entry.source == .success { entry.source = .last }
            entries[peerID, default: [:]][address] = entry
        }
    }

    /// Żaden znany adres nie zadziałał przy ostatniej próbie (do statusu „w sieci, ale nie można się połączyć”).
    func noteAllFailed(_ peerID: String, at date: Date = Date()) {
        lock.withLock { lastAllFailed[peerID] = date }
    }

    /// Ostatnia próba połączenia nie powiodła się pod żadnym adresem i od tego czasu nie było udanego połączenia.
    func isUnreachable(_ peerID: String, now: Date = Date(), window: TimeInterval = 60) -> Bool {
        lock.withLock {
            guard let failed = lastAllFailed[peerID], now.timeIntervalSince(failed) < window else { return false }
            return (lastSuccess[peerID] ?? .distantPast) < failed
        }
    }

    /// Przyczyna ostatniej nieudanej próby (do porady w statusie i komunikacie błędu).
    func failureReason(_ peerID: String) -> ConnectFailure? {
        lock.withLock { lastReason[peerID] }
    }

    func forget(_ peerID: String) {
        lock.withLock {
            lastReason[peerID] = nil
            entries[peerID] = nil
            lastSuccess[peerID] = nil
            lastAllFailed[peerID] = nil
        }
    }

    /// Kolejność prób: najpierw `preferred` (adres wybrany przez aplikację), potem świeże adresy wg źródła i czasu,
    /// dalej ręczny i ostatni; adresy, które niedawno zawiodły, na końcu.
    func candidates(for peerID: String, preferred: Address?, manual: Address? = nil, last: Address? = nil,
                    now: Date = Date()) -> [Address] {
        lock.withLock {
            var known = entries[peerID] ?? [:]
            if let manual, known[manual] == nil { known[manual] = Entry(source: .manual, seen: .distantPast) }
            if let last, known[last] == nil { known[last] = Entry(source: .last, seen: .distantPast) }
            let fresh = { (entry: Entry) in now.timeIntervalSince(entry.seen) < Self.freshness }
            let failedRecently = { (entry: Entry) in entry.failedAt.map { now.timeIntervalSince($0) < Self.failurePenalty } ?? false }
            let ordered = known.sorted { a, b in
                let (fa, fb) = (failedRecently(a.value), failedRecently(b.value))
                if fa != fb { return !fa }
                let (ra, rb) = (fresh(a.value) || a.value.source >= .manual, fresh(b.value) || b.value.source >= .manual)
                if ra != rb { return ra }
                if a.value.source != b.value.source { return a.value.source < b.value.source }
                return a.value.seen > b.value.seen
            }.map(\.key)
            var result: [Address] = []
            if let preferred, !(known[preferred].map(failedRecently) ?? false) { result.append(preferred) }
            for address in ordered where !result.contains(address) { result.append(address) }
            if let preferred, !result.contains(preferred) { result.append(preferred) }
            return Array(result.prefix(Self.maxCandidates))
        }
    }
}
