import CryptoKit
import Foundation
import os
import Network

/// Zmiana stanu przesyłania (do paska postępu i historii).
struct TransferUpdate: Sendable {
    enum Direction: Sendable { case incoming, outgoing }
    enum Phase: Sendable {
        case started(files: Int, bytes: Int64)
        case progress(bytes: Int64)
        case finished([URL])
        case failed(String)
        /// Połączenie zerwane — kolejna próba za chwilę.
        case retrying(attempt: Int)
    }

    let id: UUID
    let peerName: String
    let direction: Direction
    let phase: Phase
    /// Id urządzenia (historia, „Wyślij ponownie”).
    var peerID: String?
    /// Wysyłanie: wybrane pliki i foldery (przy starcie — do historii także po błędzie).
    var urls: [URL] = []
    /// Przesyłka w grupie (PROTOCOL 9.6) — w historii i w oknie „Sieć” przy kulce grupy.
    var groupID: String?
}

/// Zawartość schowka przesyłana między komputerami.
enum ClipboardContent: Equatable, Sendable {
    case text(String)
    /// PNG.
    case image(Data)
    /// Tekst sformatowany (PROTOCOL 7.6, `clip-rich`): zwykły tekst + RTF i/lub HTML. Bez `clip-rich` po drugiej stronie — sam tekst.
    case rich(RichText)

    /// Sam tekst (zwykły albo z formatowania); nil = obrazek.
    var plainText: String? {
        switch self {
        case let .text(text): text
        case let .rich(rich): rich.text
        case .image: nil
        }
    }
}

/// Tekst z formatowaniem ze schowka.
struct RichText: Equatable, Sendable {
    var text: String
    var rtf: Data?
    var html: String?

    /// Pola formatowania do wiadomości `clip` (RTF w base64).
    var fields: [String: Any] {
        var fields: [String: Any] = [:]
        if let rtf { fields["rtf"] = rtf.base64EncodedString() }
        if let html { fields["html"] = html }
        return fields
    }

    /// Z wiadomości `clip`: tekst z formatowaniem albo zwykły tekst (bez pól `rtf` / `html`).
    static func content(text: String, json: [String: Any]) -> ClipboardContent {
        let rtf = (json["rtf"] as? String).flatMap { Data(base64Encoded: $0) }
        let html = json["html"] as? String
        guard rtf != nil || html != nil else { return .text(text) }
        return .rich(RichText(text: text, rtf: rtf, html: html))
    }
}

/// Zdarzenia sieci dla interfejsu. Wywoływane na wątku głównym.
@MainActor
protocol FerryNodeDelegate: AnyObject {
    /// Prośba o parowanie (przychodząca albo wychodząca) — zwraca decyzję użytkownika.
    func node(_ node: FerryNode, confirmPairingWith peer: Hello, code: String, incoming: Bool) async -> Bool
    /// Parowanie zakończone (udane, odrzucone albo przerwane) — schowaj okienko z kodem.
    func node(_ node: FerryNode, pairingEndedWith peerID: String)
    func node(_ node: FerryNode, didPair peer: PairedPeer)
    /// Zwraca false, gdy „Wspólny schowek” jest wyłączony.
    func node(_ node: FerryNode, receivedClipboard content: ClipboardContent, from peer: PairedPeer) -> Bool
    func nodeAcceptsFiles(_ node: FerryNode) -> Bool
    /// Folder synchronizowany z tym urządzeniem; nil = synchronizacja z nim wyłączona.
    func node(_ node: FerryNode, syncFolderFor peer: PairedPeer) -> SyncFolder?
    /// Druga strona zmieniła coś w swoim folderze — prowadzący powinien zsynchronizować.
    func node(_ node: FerryNode, syncPokedBy peer: PairedPeer)
    /// Co wolno temu urządzeniu: oglądać ekran, sterować (z ustawień); źródło klatek i wykonawca zdarzeń.
    func node(_ node: FerryNode, remoteAccessFor peer: PairedPeer) -> RemoteAccess?
    /// Ktoś zaczął / skończył oglądać ten ekran albo sterować — do wskaźnika w pasku menu.
    func node(_ node: FerryNode, remoteSession peer: PairedPeer, kind: RemoteKind, active: Bool)
    func node(_ node: FerryNode, transfer: TransferUpdate)
    /// Stan tego komputera dla drugiego; nil = udostępnianie wyłączone (PROTOCOL 7.1).
    func nodeStatus(_ node: FerryNode) -> PeerStatus?
    /// Schowek dla `clip-get` (PROTOCOL 7.2).
    func nodeClipboardForPull(_ node: FerryNode) -> ClipboardPull
    /// Pliki przeciągnięte przez krawędź dotarły (id paczki, ścieżki najwyższego poziomu w folderze tymczasowym).
    func node(_ node: FerryNode, dragReceived batch: String, urls: [URL])
    /// Pliki skopiowane do schowka po drugiej stronie (PROTOCOL 7.7): czy je przyjmować.
    func nodeAcceptsClipboardFiles(_ node: FerryNode) -> Bool
    /// Pliki ze schowka drugiej strony dotarły (w folderze tymczasowym) — do wstawienia do schowka.
    func node(_ node: FerryNode, clipboardFiles urls: [URL], from peer: PairedPeer)
    /// „Pytaj przed przyjęciem plików”: decyzja użytkownika (najwyżej `FerryNode.approvalTimeout`, potem odmowa).
    func node(_ node: FerryNode, approveFiles count: Int, bytes: Int64, from peer: PairedPeer, timeout: TimeInterval) async -> Bool
    /// false = ten komputer jest rozłączony (sparowany, ale nic z nim nie wymieniamy) — połączenie dostaje błąd `paused`.
    func node(_ node: FerryNode, allowsSessionFrom peerID: String) -> Bool
    /// Druga strona nas rozłączyła (`pause`) albo połączyła z powrotem (`resume`).
    /// `reason`: nil = kliknięcie użytkownika, `auto` = łączenie automatyczne po starcie, `quit` = zamknięcie Ferry.
    func node(_ node: FerryNode, peer peerID: String, pausedUs: Bool, reason: String?)
    /// „Pytaj przed zmianą plików w Ferry Sync”: drugi komputer (prowadzący) chce nadpisać albo usunąć plik.
    func node(_ node: FerryNode, approveSyncChange path: String, deletion: Bool, from peer: PairedPeer, timeout: TimeInterval) async -> Bool
    /// Komputer dołączył do grupy przez ten Mac (albo ten Mac przez niego) — PROTOCOL 9.
    func node(_ node: FerryNode, joinedGroup group: String, peer: PairedPeer, incoming: Bool)
    /// Błędny PIN w grupie (od drugiej strony albo jej potwierdzenie się nie zgadza).
    func node(_ node: FerryNode, groupPINFailed group: String, locked: Bool)
    /// Sparowany komputer wyszedł z grupy (`group-leave`).
    func node(_ node: FerryNode, peer peerID: String, leftGroup group: String)
    /// Wspólny folder grupy (PROTOCOL 9.7) — nil, gdy tu wyłączony albo komputer nie jest w tej grupie.
    func node(_ node: FerryNode, groupSyncFolder group: String, for peer: PairedPeer) -> SyncFolder?
    /// Członek grupy prosi o rundę synchronizacji folderu grupy.
    func node(_ node: FerryNode, groupSyncPokedBy peer: PairedPeer, group: String)
    /// Członek grupy zaczął albo skończył nadawać ekran grupie (`group-stream`).
    func node(_ node: FerryNode, peer peerID: String, groupStream group: String, on: Bool)
}

extension FerryNodeDelegate {
    func nodeAcceptsClipboardFiles(_ node: FerryNode) -> Bool { false }
    func node(_ node: FerryNode, clipboardFiles urls: [URL], from peer: PairedPeer) {}
    func node(_ node: FerryNode, allowsSessionFrom peerID: String) -> Bool { true }
    func node(_ node: FerryNode, peer peerID: String, pausedUs: Bool, reason: String?) {}
    func node(_ node: FerryNode, approveFiles count: Int, bytes: Int64, from peer: PairedPeer, timeout: TimeInterval) async -> Bool { true }
    func node(_ node: FerryNode, approveSyncChange path: String, deletion: Bool, from peer: PairedPeer,
              timeout: TimeInterval) async -> Bool { true }
    func node(_ node: FerryNode, joinedGroup group: String, peer: PairedPeer, incoming: Bool) {}
    func node(_ node: FerryNode, groupPINFailed group: String, locked: Bool) {}
    func node(_ node: FerryNode, peer peerID: String, leftGroup group: String) {}
    func node(_ node: FerryNode, groupSyncFolder group: String, for peer: PairedPeer) -> SyncFolder? { nil }
    func node(_ node: FerryNode, groupSyncPokedBy peer: PairedPeer, group: String) {}
    func node(_ node: FerryNode, peer peerID: String, groupStream group: String, on: Bool) {}
}

/// Serwer i klient protokołu Ferry (docs/PROTOCOL.md).
final class FerryNode: @unchecked Sendable {
    static let defaultPort: UInt16 = 47800
    static let chunkSize = 256 * 1024
    /// Pliki do tej wielkości idą w potoku (PROTOCOL 7.8) — wiele małych plików bez dwóch okrążeń sieci na każdy.
    static let pipelineMaxSize: Int64 = 1024 * 1024
    /// Najwięcej plików w potoku bez odebranego `ok`.
    static let pipelineWindow = 32
    static let maxClipboardBytes = 1_048_576
    static let maxImageBytes: Int64 = 32 * 1_048_576
    /// Trwające rozmowy od sparowanych komputerów — rozłączenie przerywa je od razu (podgląd, sterowanie, wspólna mysz).
    private let sessionsLock = NSLock()
    nonisolated(unsafe) private var activeSessions: [String: [ObjectIdentifier: FrameChannel]] = [:]

    func dropSessions(of peerID: String) {
        let channels = sessionsLock.withLock { activeSessions.removeValue(forKey: peerID).map { Array($0.values) } ?? [] }
        channels.forEach { $0.close() }
    }

    private func track(_ channel: FrameChannel, for peerID: String, active: Bool) {
        sessionsLock.withLock {
            if active { activeSessions[peerID, default: [:]][ObjectIdentifier(channel)] = channel }
            else { activeSessions[peerID]?[ObjectIdentifier(channel)] = nil }
        }
    }

    /// Odbiór nie mógł zapisać pliku na tym Macu (to nie sieć): zgoda macOS na folder Pobrane albo brak miejsca.
    static var localWriteFailure: String {
        String(localized: "Nie można zapisać pliku w folderze Pobrane/Ferry — sprawdź wolne miejsce i zgodę macOS: Ustawienia systemowe → Prywatność i ochrona → Pliki i foldery → Ferry → Pobrane.")
    }

    /// Ile czekamy na „Akceptuj” przy przychodzących plikach — nadawca bez `wait` czeka na odpowiedź 30 s (Windows 1.4).
    static let approvalTimeout: TimeInterval = 25
    /// Z nadawcą, który zna `wait` (PROTOCOL 8.4): do 2 minut, z `wait` co `waitInterval`.
    static let longApprovalTimeout: TimeInterval = 120
    nonisolated(unsafe) static var waitInterval: TimeInterval = 10
    /// Ile nadawca czeka na odpowiedź (każde `wait` liczy od nowa).
    nonisolated(unsafe) static var replyTimeout: TimeInterval = 30

    /// Czeka na decyzję użytkownika. Druga strona zna `wait` → do 2 min, podtrzymywane co chwilę; inaczej `short`.
    func waitForDecision(on session: Session, short: TimeInterval, _ decide: (TimeInterval) async -> Bool) async -> Bool {
        let canWait = session.has(Caps.wait)
        let timeout = canWait ? Self.longApprovalTimeout : short
        session.channel.channel.setTimeout(timeout + 5)
        let channel = session.channel
        let keepalive: Task<Void, Never>? = canWait ? Task {
            while true {
                try? await Task.sleep(for: .seconds(Self.waitInterval))
                if Task.isCancelled { return }
                try? await channel.send(["t": "wait"])
            }
        } : nil
        let decision = await decide(timeout)
        // Ostatnie `wait` musi wyjść przed odpowiedzią — czekamy, aż zadanie podtrzymujące naprawdę się skończy.
        keepalive?.cancel()
        await keepalive?.value
        return decision
    }

    let identity: LocalIdentity
    let store: PeerStore
    /// Znane adresy sparowanych komputerów (odzyskiwanie łączności, PROTOCOL 1 / 7.0).
    let addresses = PeerAddresses()
    /// Dziennik sieci (Konsola → com.local.ferry): etapy i przyczyny awarii; adresy prywatne, bez treści i nazw plików.
    static let log = Logger(subsystem: "com.local.ferry", category: "net")
    let downloads: URL
    @MainActor weak var delegate: FerryNodeDelegate?

    private(set) var port: UInt16 = 0
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ferry.node")
    private let lock = NSLock()
    private var pairingInProgress = false
    /// Grupy tego komputera (PROTOCOL 9); nil = grupy wyłączone (np. testy bez grup).
    var groups: GroupStore?
    /// Trwające dołączenia do grup (przychodzące) — najwyżej `maxGroupJoins` naraz.
    private var groupJoins = 0
    /// Przesyłki w grupie: id przesyłania → id grupy (PROTOCOL 9.6).
    private var transferGroups: [UUID: String] = [:]

    func tagTransfer(_ id: UUID, group: String?) {
        lock.withLock { transferGroups[id] = group }
    }

    private func transferGroup(_ id: UUID) -> String? { lock.withLock { transferGroups[id] } }
    static let maxGroupJoins = 2
    /// Tryb gościa włączony (PROTOCOL 7.4): niesparowane urządzenia mogą przysłać pliki.
    var guestAllowed: (@Sendable () -> Bool)?
    private static let guestMessages: Set<String> = ["files", "file", "file-end", "bye"]

    /// Folder na paczki przeciągane przez krawędź (PROTOCOL 7.5).
    static let dragRoot = FileManager.default.temporaryDirectory.appending(path: "Ferry-drag")

    /// Folder tymczasowy paczki; nil, gdy id nie jest bezpieczne (tylko litery, cyfry, „-”, do 64 znaków).
    static func dragFolder(_ batch: String?) -> URL? {
        guard let batch, (1...64).contains(batch.count),
              batch.unicodeScalars.allSatisfy({ ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" }) else { return nil }
        return dragRoot.appending(path: batch, directoryHint: .isDirectory)
    }

    /// Tylko testy: zerwij połączenie po tylu wysłanych bajtach danych (raz).
    var testDropAfterBytes: Int64?
    /// Tylko testy: ile bajtów danych plików naprawdę wysłano (bez pominiętych przy wznowieniu).
    private(set) var testBytesOnWire: Int64 = 0

    init(identity: LocalIdentity, store: PeerStore, downloads: URL) {
        self.identity = identity
        self.store = store
        self.downloads = downloads
    }

    // MARK: Serwer

    /// Nasłuchuje na pierwszym wolnym porcie z zakresu (domyślnie 47800–47809).
    func start(preferredPort: UInt16 = FerryNode.defaultPort, attempts: UInt16 = 10) throws {
        var lastError: Error = FerryError.unreachable
        for candidate in preferredPort..<(preferredPort + attempts) {
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: candidate)!)
                let ready = try waitUntilReady(listener)
                guard ready else { listener.cancel(); continue }
                port = candidate
                adopt(listener)
                return
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func waitUntilReady(_ listener: NWListener) throws -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        var result = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: result = true; semaphore.signal()
            case .failed, .cancelled: semaphore.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            let channel = FrameChannel(connection: connection)
            Task { await self.handleIncoming(channel) }
        }
        listener.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 3)
        listener.stateUpdateHandler = nil
        return result
    }

    func stop() {
        listenerLock.withLock { stopped = true }
        let current = listenerLock.withLock { () -> NWListener? in
            defer { listener = nil }
            return listener
        }
        current?.cancel()
    }

    // MARK: Nasłuch odporny na zmiany sieci

    private let listenerLock = NSLock()
    nonisolated(unsafe) private var stopped = false
    nonisolated(unsafe) private var restarting = false

    /// Nasłuch ze stałym obserwatorem stanu: przejście w `failed`/`waiting` (zmiana sieci, uśpienie) = ponowne uruchomienie
    /// na tym samym porcie (wcześniej nasłuch cicho przestawał przyjmować połączenia — „oni do mnie nie, ja do nich tak”).
    private func adopt(_ listener: NWListener) {
        listenerLock.withLock { self.listener = listener }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .failed, .waiting: self.restartListener(replacing: listener)
            default: break
            }
        }
    }

    /// Test: nasłuch „pada” jak po zmianie sieci (anulowany bez wiedzy węzła).
    func breakListenerForTests() {
        listenerLock.withLock { listener }?.cancel()
    }

    /// Czy nasłuch działa; jeśli nie — uruchamia go ponownie (wołane co kilka sekund i po wybudzeniu).
    @discardableResult
    func ensureListening() -> Bool {
        guard let current = listenerLock.withLock({ listener }) else { return false }
        if case .ready = current.state { return true }
        restartListener(replacing: current)
        return false
    }

    private func restartListener(replacing old: NWListener, attempt: Int = 0) {
        let proceed = listenerLock.withLock { () -> Bool in
            guard !stopped, listener === old, attempt > 0 || !restarting else { return false }
            restarting = true
            return true
        }
        guard proceed else { return }
        Self.log.notice("Nasłuch na porcie \(self.port, privacy: .public) nie działa — ponowne uruchomienie (próba \(attempt + 1, privacy: .public))")
        DispatchQueue.global().asyncAfter(deadline: .now() + (attempt == 0 ? 0.5 : 5)) { [weak self] in
            guard let self else { return }
            old.stateUpdateHandler = nil
            old.cancel()
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            if let port = NWEndpoint.Port(rawValue: self.port), let fresh = try? NWListener(using: parameters, on: port),
               (try? self.waitUntilReady(fresh)) == true {
                let keep = self.listenerLock.withLock { () -> Bool in
                    self.restarting = false
                    return !self.stopped && self.listener === old
                }
                if keep { self.adopt(fresh) } else { fresh.cancel() }
            } else {
                // Port chwilowo zajęty / brak sieci — próbujemy dalej co 5 s (port zostaje ten sam, bo jest w rozgłoszeniach).
                self.restartListener(replacing: old, attempt: attempt + 1)
            }
        }
    }

    private func beginPairing() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !pairingInProgress else { return false }
        pairingInProgress = true
        return true
    }

    private func endPairing() {
        lock.lock()
        pairingInProgress = false
        lock.unlock()
    }

    /// Czy wolno teraz przyjąć dołączenie do grupy `id`: nil albo kod błędu (PROTOCOL 9). Rezerwuje miejsce.
    private func reserveGroupJoin(_ id: String) -> String? {
        guard let group = groups?.group(id) else { return "no-group" }
        guard !group.locked else { return "group-locked" }
        return lock.withLock {
            guard groupJoins < Self.maxGroupJoins else { return "busy" }
            groupJoins += 1
            return nil
        }
    }

    private func releaseGroupJoin() {
        lock.withLock { groupJoins = max(0, groupJoins - 1) }
    }

    private func handleIncoming(_ channel: FrameChannel) async {
        // Rezerwacje z uzgadniania zwalniane zawsze — także gdy uzgadnianie przerwie się po rezerwacji
        // (zła wiadomość, zerwana sieć). Inaczej parowanie / dołączanie do grup zostawało „zajęte” do restartu.
        var reservedPairing = false
        var reservedGroup = false
        defer {
            if reservedPairing { endPairing() }
            if reservedGroup { releaseGroupJoin() }
        }
        do {
            try await channel.start()
            channel.setTimeout(10)
            let session = try await Handshake.server(channel, identity: identity, keyFor: { store.key(for: $0) }, canPair: {
                reservedPairing = beginPairing()
                return reservedPairing
            }, canGuest: { guestAllowed?() ?? false }, canJoinGroup: { id in
                let refusal = reserveGroupJoin(id)
                reservedGroup = refusal == nil
                return refusal
            })
            if session.mode == .group {
                _ = try await runGroupJoin(session, groupID: session.peer.group ?? "", pin: nil, host: channel.remoteHost, port: nil)
            } else if session.mode == .pair {
                _ = try await runPairing(session, host: channel.remoteHost, port: nil, incoming: true)
            } else if session.mode == .guest {
                // Gość: tylko pliki, pod nazwą „… (gość)”, bez zapisywania urządzenia.
                let guest = PairedPeer.guest(id: session.peer.id, name: String(localized: "\(session.peer.name) (gość)"),
                                             platform: session.peer.platform)
                try await serve(session, guest: guest)
            } else {
                store.touch(id: session.peer.id, name: session.peer.name, host: channel.remoteHost, port: nil)
                let peerID = session.peer.id
                // Adres, z którego ten komputer się łączy, też jest kandydatem (port — ten, na którym zwykle słucha).
                if let remote = channel.remoteHost {
                    addresses.note(peerID, host: remote, port: store.peer(peerID)?.lastPort ?? Self.defaultPort, source: .incoming)
                }
                let allowed = await MainActor.run { self.delegate?.node(self, allowsSessionFrom: peerID) ?? true }
                guard allowed else {
                    // Rozłączony: przechodzi tylko „pause”/„resume” (druga strona łączy z powrotem), reszta dostaje błąd.
                    session.channel.channel.setTimeout(10)
                    let first = try? await session.channel.receive()
                    if case let .message(json)? = first, let type = json["t"] as? String, type == "pause" || type == "resume" {
                        try? await session.channel.send(["t": "ok"])
                        let reason = json["reason"] as? String
                        await MainActor.run { self.delegate?.node(self, peer: peerID, pausedUs: type == "pause", reason: reason) }
                    } else {
                        try? await session.channel.send(["t": "error", "code": "paused"])
                    }
                    channel.close()
                    return
                }
                track(channel, for: peerID, active: true)
                defer { track(channel, for: peerID, active: false) }
                try await serve(session)
            }
        } catch {
            // Pojedyncze nieudane połączenie nie wymaga komunikatu (np. skaner portów, zerwana sieć).
        }
        channel.close()
    }

    /// Obsługa sparowanego połączenia: schowek, pliki, rozszerzenia (PROTOCOL 4, 6).
    private func serve(_ session: Session, guest: PairedPeer? = nil) async throws {
        guard let peer = guest ?? store.peer(session.peer.id) else { throw FerryError.notPaired }
        let channel = session.channel
        var receiver: FileReceiver?
        var batch: String?
        var image: ImageReceiver?
        var drag: URL?
        /// Paczka to pliki ze schowka (PROTOCOL 7.7), nie przeciąganie.
        var clipboardFiles = false
        /// Błąd zapisu w potoku (PROTOCOL 7.8): nadawca jeszcze wysyła — dane pomijamy, na każde `file-end` odpowiadamy tym błędem.
        var pipelineFailure: String?
        var lastIncomingReport = Date.distantPast
        defer {
            receiver?.abort()
            if let batch, let receiver { rememberBatch(batch, topLevel: receiver.topLevel) }
        }
        while true {
            channel.channel.setTimeout(30)
            let incoming = try await channel.receive()
            switch incoming {
            case .chunk where pipelineFailure != nil:
                continue
            case let .chunk(data):
                if let image {
                    try image.append(data)
                } else if let receiver {
                    try receiver.append(data)
                    // Postęp także w trakcie dużego pliku (wcześniej tylko po każdym pliku — pasek skakał z 0 na 100%).
                    if drag == nil, Date().timeIntervalSince(lastIncomingReport) > 0.2 {
                        lastIncomingReport = Date()
                        await report(receiver.transferID, peer, .incoming, .progress(bytes: receiver.totalBytes))
                    }
                } else {
                    throw FerryError.protocolViolation("dane bez pliku")
                }
            case let .message(json):
                if guest != nil, !Self.guestMessages.contains(json["t"] as? String ?? "") {
                    try await channel.send(["t": "error", "code": "not-paired"])
                    return
                }
                switch json["t"] as? String {
                case "clip":
                    guard let text = json["text"] as? String else { throw FerryError.protocolViolation("clip") }
                    guard text.utf8.count <= Self.maxClipboardBytes else {
                        try await channel.send(["t": "error", "code": "too-big"])
                        continue
                    }
                    let content = session.has(Caps.clipRich) ? RichText.content(text: text, json: json) : .text(text)
                    let accepted = await MainActor.run { delegate?.node(self, receivedClipboard: content, from: peer) ?? false }
                    try await channel.send(accepted ? ["t": "ok"] : ["t": "error", "code": "disabled"])
                case "clip-image":
                    let size = (json["size"] as? NSNumber)?.int64Value ?? -1
                    guard size >= 0, size <= Self.maxImageBytes else {
                        try await channel.send(["t": "error", "code": "too-big"])
                        throw FerryError.protocolViolation("clip-image")
                    }
                    image = ImageReceiver(expected: size)
                case "clip-image-end":
                    guard let pending = image, let hash = json["sha256"] as? String else { throw FerryError.protocolViolation("clip-image-end") }
                    image = nil
                    guard let png = pending.finish(sha256: hash) else {
                        try await channel.send(["t": "error", "code": "checksum"])
                        continue
                    }
                    let accepted = await MainActor.run { delegate?.node(self, receivedClipboard: .image(png), from: peer) ?? false }
                    try await channel.send(accepted ? ["t": "ok"] : ["t": "error", "code": "disabled"])
                case "files":
                    // Pliki ze schowka (PROTOCOL 7.7): zależą od wspólnego schowka, nie od „Odbieraj pliki”, i bez pytania.
                    let clipFolder = guest == nil && session.has(Caps.clipFiles) ? Self.dragFolder(json["clip"] as? String) : nil
                    let accepts = if clipFolder != nil {
                        await MainActor.run { delegate?.nodeAcceptsClipboardFiles(self) ?? false }
                    } else if guest != nil {
                        true
                    } else {
                        await MainActor.run { delegate?.nodeAcceptsFiles(self) ?? false }
                    }
                    guard accepts else {
                        try await channel.send(["t": "error", "code": "disabled"])
                        continue
                    }
                    let count = json["count"] as? Int ?? 0
                    let bytes = (json["bytes"] as? NSNumber)?.int64Value ?? 0
                    // Przeciąganie przez krawędź robi sam użytkownik — bez pytania; reszta może czekać na „Akceptuj”.
                    let dragging = guest == nil && session.has(Caps.kvmDrag) && Self.dragFolder(json["drag"] as? String) != nil
                    if !dragging, clipFolder == nil {
                        let delegate = await MainActor.run { self.delegate }
                        let approved = await waitForDecision(on: session, short: Self.approvalTimeout) { timeout in
                            await delegate?.node(self, approveFiles: count, bytes: bytes, from: peer, timeout: timeout) ?? true
                        }
                        guard approved else {
                            try await channel.send(["t": "error", "code": "declined"])
                            continue
                        }
                    }
                    if let batch, let receiver { rememberBatch(batch, topLevel: receiver.topLevel) }
                    batch = session.has(Caps.resume) ? json["batch"] as? String : nil
                    // Przeciąganie przez krawędź: pliki do folderu tymczasowego, potem upuszczenie pod kursorem.
                    drag = guest == nil && session.has(Caps.kvmDrag) ? Self.dragFolder(json["drag"] as? String) : nil
                    clipboardFiles = clipFolder != nil
                    if let clipFolder { drag = clipFolder }
                    if let drag { try? FileManager.default.createDirectory(at: drag, withIntermediateDirectories: true) }
                    receiver = FileReceiver(directory: drag ?? downloads, transferID: UUID(), peerName: peer.name,
                                            topLevel: batch.flatMap(recalledBatch) ?? [:])
                    // Przesyłka w grupie, do której oboje należymy (PROTOCOL 9.6) — tylko znacznik w historii.
                    if guest == nil, let group = (json["group"] as? String)?.lowercased(), groups?.group(group) != nil {
                        tagTransfer(receiver!.transferID, group: group)
                    }
                    try await channel.send(["t": "ok"])
                    if drag == nil { await report(receiver!.transferID, peer, .incoming, .started(files: count, bytes: bytes)) }
                case "file" where pipelineFailure != nil:
                    continue
                case "file-end" where pipelineFailure != nil:
                    try await channel.send(["t": "error", "code": pipelineFailure!])
                case "file":
                    guard let receiver, let name = json["name"] as? String,
                          let size = (json["size"] as? NSNumber)?.int64Value, size >= 0 else {
                        throw FerryError.protocolViolation("file")
                    }
                    // Mały plik w potoku (PROTOCOL 7.8): bez `offset` — od zera, odpowiedź dopiero po `file-end`.
                    let nowait = session.has(Caps.pipeline) && json["nowait"] as? Bool == true
                    if session.has(Caps.resume), !nowait {
                        let offset: Int64
                        do {
                            offset = try receiver.begin(name: name, size: size, key: json["key"] as? String)
                        } catch let FileReceiver.Failure.code(code) {
                            try await channel.send(["t": "error", "code": code])
                            // Na tym Macu też widać przyczynę (zapis do Pobranych to nie problem sieci).
                            if code == "io", drag == nil {
                                await report(receiver.transferID, peer, .incoming, .failed(Self.localWriteFailure))
                            }
                            throw FerryError.remote(code: code, message: nil)
                        }
                        try await channel.send(["t": "offset", "bytes": offset])
                    } else if nowait {
                        do {
                            try receiver.begin(name: name, size: size)
                        } catch let FileReceiver.Failure.code(code) {
                            // Odpowiedź dopiero na `file-end` (nadawca nie czeka) — do tego czasu pomijamy dane.
                            pipelineFailure = code
                            if code == "io", drag == nil {
                                await report(receiver.transferID, peer, .incoming, .failed(Self.localWriteFailure))
                            }
                        }
                    } else {
                        try receiver.begin(name: name, size: size)
                    }
                case "file-end":
                    guard let receiver, let hash = json["sha256"] as? String else { throw FerryError.protocolViolation("file-end") }
                    do {
                        try receiver.finish(sha256: hash)
                        try await channel.send(["t": "ok"])
                        if drag == nil { await report(receiver.transferID, peer, .incoming, .progress(bytes: receiver.totalBytes)) }
                    } catch let FileReceiver.Failure.code(code) {
                        try await channel.send(["t": "error", "code": code])
                        await report(receiver.transferID, peer, .incoming, .failed(code == "io" ? Self.localWriteFailure : FerryError.describe(code)))
                    }
                case "bye":
                    if clipboardFiles, let receiver, !receiver.saved.isEmpty {
                        let saved = receiver.saved
                        await MainActor.run { delegate?.node(self, clipboardFiles: saved, from: peer) }
                    } else if let drag, let receiver, !receiver.saved.isEmpty {
                        let saved = receiver.saved
                        await MainActor.run { delegate?.node(self, dragReceived: drag.lastPathComponent, urls: saved) }
                    } else if let receiver, !receiver.saved.isEmpty {
                        await report(receiver.transferID, peer, .incoming, .finished(receiver.saved))
                    }
                    return
                case "pause", "resume":
                    try await channel.send(["t": "ok"])
                    let paused = json["t"] as? String == "pause"
                    let peerID = peer.id
                    let reason = json["reason"] as? String
                    await MainActor.run { delegate?.node(self, peer: peerID, pausedUs: paused, reason: reason) }
                case let type?:
                    // Rozszerzenia z osobnych plików (sync, ekran, wspólna mysz) przejmują połączenie.
                    if try await serveExtension(type, json: json, session: session, peer: peer) { return }
                default:
                    throw FerryError.protocolViolation("nieznana wiadomość")
                }
            }
        }
    }

    /// Obsługa rozszerzeń; `true` = rozmowa zakończona. Domyślnie: nieznana wiadomość.
    func serveExtension(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool {
        if try await serveSync(type, json: json, session: session, peer: peer) { return false }
        if try await serveStatus(type, session: session) { return false }
        if try await serveClipGet(type, session: session) { return false }
        if try await serveGroupLeave(type, json: json, session: session, peer: peer) { return false }
        if try await serveGroupStream(type, json: json, session: session, peer: peer) { return false }
        if try await serveDisplays(type, session: session, peer: peer) { return false }
        if try await serveScreen(type, json: json, session: session, peer: peer) { return true }
        throw FerryError.protocolViolation("nieznana wiadomość \(type)")
    }

    // MARK: Paczki (wznawianie)

    private var batches: [String: (date: Date, topLevel: [String: String])] = [:]

    private func rememberBatch(_ id: String, topLevel: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        batches = batches.filter { Date().timeIntervalSince($0.value.date) < FileReceiver.partialLifetime }
        batches[id] = (Date(), topLevel)
    }

    private func recalledBatch(_ id: String) -> [String: String]? {
        lock.lock()
        defer { lock.unlock() }
        return batches[id]?.topLevel
    }

    // MARK: Parowanie

    /// Wspólne dla obu stron: kod, decyzja użytkownika, wymiana `pair-ok` / `pair-no` (PROTOCOL 3.4).
    private func runPairing(_ session: Session, host: String?, port: UInt16?, incoming: Bool) async throws -> PairedPeer? {
        guard let code = session.code, let pairKey = session.pairKey else { throw FerryError.protocolViolation("brak kodu") }
        let channel = session.channel
        channel.channel.setTimeout(120)
        let peerID = session.peer.id

        // Decyzja drugiej strony może przyjść, zanim użytkownik kliknie — „nie” od razu chowa okienko.
        let remoteDecision = Task { () -> Bool in
            let incoming = try await channel.receive()
            guard case let .message(json) = incoming else { throw FerryError.protocolViolation("pair") }
            let ok = json["t"] as? String == "pair-ok"
            if !ok { await MainActor.run { self.delegate?.node(self, pairingEndedWith: peerID) } }
            return ok
        }
        let accepted: Bool = await {
            guard let delegate = await MainActor.run(body: { self.delegate }) else { return false }
            return await delegate.node(self, confirmPairingWith: session.peer, code: code, incoming: incoming)
        }()
        try? await channel.send(["t": accepted ? "pair-ok" : "pair-no"])
        guard accepted else {
            await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
            channel.close()
            throw FerryError.declined
        }
        let theirs: Bool
        do {
            theirs = try await remoteDecision.value
        } catch {
            await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
            throw error
        }
        await MainActor.run { delegate?.node(self, pairingEndedWith: peerID) }
        guard theirs else { throw FerryError.declined }
        let peer = PairedPeer(id: peerID, name: session.peer.name, platform: session.peer.platform, key: pairKey,
                              lastHost: host, lastPort: port)
        store.save(peer)
        await MainActor.run { delegate?.node(self, didPair: peer) }
        channel.close()
        return peer
    }

    /// Paruje z urządzeniem pod adresem (z wykrywania albo wpisanym ręcznie).
    @discardableResult
    func pair(host: String, port: UInt16) async throws -> PairedPeer {
        guard beginPairing() else { throw FerryError.remote(code: "busy", message: nil) }
        defer { endPairing() }
        let channel = try await FrameChannel.connect(host: host, port: port)
        defer { channel.close() }
        channel.setTimeout(10)
        let session = try await Handshake.client(channel, identity: identity, pairedKey: nil)
        guard let peer = try await runPairing(session, host: host, port: port, incoming: false) else { throw FerryError.declined }
        return peer
    }

    // MARK: Klient (sparowany)

    /// Połączenie z odzyskiwaniem adresu: gdy pod wskazanym adresem nie da się połączyć, próbujemy innych znanych
    /// (rozgłoszenia z kilku interfejsów, udane i przychodzące połączenia, ręczny, ostatni). Ponawiamy tylko nieudane
    /// nawiązanie połączenia (nic jeszcze nie zostało wysłane), a uzgadnianie z kluczem parowania potwierdza, że to
    /// właściwy komputer.
    func openSession(to peer: PairedPeer, host: String, port: UInt16) async throws -> Session {
        if peer.isGuest { return try await connectSession(to: peer, host: host, port: port, timeout: 5) }
        let stored = store.peer(peer.id)
        let candidates = addresses.candidates(
            for: peer.id, preferred: .init(host: host, port: port),
            manual: stored?.manualHost.map { .init(host: $0, port: stored?.manualPort ?? Self.defaultPort) },
            last: stored?.lastHost.map { .init(host: $0, port: stored?.lastPort ?? Self.defaultPort) })
        var firstError: Error?
        var unknownSeen = false
        for (index, address) in candidates.enumerated() {
            do {
                let session: Session
                do {
                    session = try await connectSession(to: peer, host: address.host, port: address.port, timeout: index == 0 ? 5 : 3)
                } catch FerryError.unknownDevice where index == 0 {
                    // Tuż po sparowaniu druga strona mogła jeszcze nie zapisać klucza — jedno ponowienie po chwili.
                    try await Task.sleep(nanoseconds: 300_000_000)
                    session = try await connectSession(to: peer, host: address.host, port: address.port, timeout: 5)
                }
                addresses.note(peer.id, host: address.host, port: address.port, source: .success)
                return session
            } catch let FerryError.remote(code, message) where code != "unknown-device" {
                // Właściwy komputer odpowiedział sensownym błędem — inne adresy nic nie zmienią.
                throw FerryError.remote(code: code, message: message)
            } catch {
                if case FerryError.unknownDevice = error { unknownSeen = true }
                let reason = ConnectDiagnostics.take(host: address.host, port: address.port)
                addresses.noteFailure(peer.id, host: address.host, port: address.port, reason: reason)
                Self.log.info("""
                    Połączenie z \(peer.id.prefix(4), privacy: .public) pod \(address.host, privacy: .private):\(address.port, privacy: .public)                     nieudane — etap: \(reason == nil ? "uzgadnianie" : "nawiązanie", privacy: .public),                     przyczyna: \(reason?.rawValue ?? String(describing: error), privacy: .public)
                    """)
                firstError = firstError ?? error
            }
        }
        Self.log.notice("Połączenie z \(peer.id.prefix(4), privacy: .public): żaden z \(candidates.count, privacy: .public) adresów nie zadziałał")
        addresses.noteAllFailed(peer.id)
        // Pod którymś adresem odpowiedziało Ferry, które nas nie zna → to sprawa parowania, nie sieci.
        throw unknownSeen ? FerryError.unknownDevice : (firstError ?? FerryError.unreachable)
    }

    private func connectSession(to peer: PairedPeer, host: String, port: UInt16, timeout: TimeInterval) async throws -> Session {
        let channel = try await FrameChannel.connect(host: host, port: port, timeout: timeout)
        channel.setTimeout(10)
        do {
            // Pusty klucz = wysyłka jako gość (PROTOCOL 7.4) — bez parowania.
            let session = peer.isGuest ? try await Handshake.clientGuest(channel, identity: identity)
                                       : try await Handshake.client(channel, identity: identity, pairedKey: peer.key)
            guard session.peer.id == peer.id else { throw FerryError.unknownDevice }
            if !peer.isGuest { store.touch(id: peer.id, name: session.peer.name, host: host, port: port) }
            return session
        } catch FerryError.remote(code: "unknown-device", _) {
            channel.close()
            throw FerryError.unknownDevice
        } catch {
            channel.close()
            throw error
        }
    }

    /// Sprawdza, które sparowane urządzenie odpowiada pod adresem (połączenie + `auth` + `bye`, PROTOCOL 7.0).
    /// nil = nikt nie słucha albo urządzenie niesparowane. Służy też jako „ping” (np. przez Tailscale).
    func identify(host: String, port: UInt16, timeout: TimeInterval = 3) async -> PairedPeer? {
        guard let channel = try? await FrameChannel.connect(host: host, port: port, timeout: timeout) else { return nil }
        defer { channel.close() }
        channel.setTimeout(timeout + 2)
        guard let session = try? await Handshake.clientAny(channel, identity: identity, keyFor: { store.key(for: $0) }) else { return nil }
        try? await session.channel.send(["t": "bye"])
        store.touch(id: session.peer.id, name: session.peer.name, host: host, port: port)
        addresses.note(session.peer.id, host: host, port: port, source: .success)
        return store.peer(session.peer.id)
    }

    func sendClipboard(_ text: String, to peer: PairedPeer, host: String, port: UInt16) async throws {
        try await sendClipboard(.text(text), to: peer, host: host, port: port)
    }

    /// Tekst albo obrazek (PNG). Obrazek tylko, gdy druga strona zna `clip-image` — inaczej `unsupported`.
    func sendClipboard(_ content: ClipboardContent, to peer: PairedPeer, host: String, port: UInt16) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        let channel = session.channel
        channel.channel.setTimeout(30)
        switch content {
        case .text, .rich:
            try await channel.send(try Self.clipMessage(content, session: session))
        case let .image(png):
            guard session.has(Caps.clipImage) else { throw FerryError.remote(code: "unsupported", message: nil) }
            guard Int64(png.count) <= Self.maxImageBytes else { throw FerryError.remote(code: "too-big", message: nil) }
            try await channel.send(["t": "clip-image", "format": "png", "size": png.count])
            var offset = 0
            while offset < png.count {
                let end = min(offset + Self.chunkSize, png.count)
                try await channel.send(chunk: png.subdata(in: offset..<end))
                offset = end
            }
            try await channel.send(["t": "clip-image-end", "sha256": FerryCrypto.sha256Hex(png)])
        }
        _ = try await channel.expect("ok")
        try? await channel.send(["t": "bye"])
    }

    /// Wiadomość `clip` z tekstem; formatowanie tylko dla strony z `clip-rich` i gdy całość mieści się w jednej ramce.
    static func clipMessage(_ content: ClipboardContent, session: Session) throws -> [String: Any] {
        guard let text = content.plainText else { throw FerryError.protocolViolation("clip") }
        guard text.utf8.count <= maxClipboardBytes else { throw FerryError.remote(code: "too-big", message: nil) }
        var message: [String: Any] = ["t": "clip", "text": text]
        if case let .rich(rich) = content, session.has(Caps.clipRich) {
            let withFormat = message.merging(rich.fields) { a, _ in a }
            // Zapas na szyfrowanie i nagłówek ramki; za duże formatowanie — sam tekst.
            if let data = try? JSONSerialization.data(withJSONObject: withFormat), data.count <= FrameChannel.maxPayload - 1024 {
                message = withFormat
            }
        }
        return message
    }

    /// Opóźnienia kolejnych prób po zerwaniu połączenia (PROTOCOL 6.1).
    static var retryDelays: [TimeInterval] = [2, 5, 10]

    /// Wysyła pliki i foldery (rekurencyjnie, ze ścieżkami względnymi). Po zerwaniu ponawia i wznawia.
    /// `dragBatch` — przeciąganie przez krawędź (PROTOCOL 7.5): odbiorca upuści pliki pod kursorem zamiast do Pobranych.
    /// `clipBatch` — pliki skopiowane do schowka (PROTOCOL 7.7): tylko do strony z `clip-files`, inaczej `unsupported`.
    func sendFiles(_ urls: [URL], to peer: PairedPeer, host: String, port: UInt16, transferID: UUID = UUID(),
                   dragBatch: String? = nil, group: String? = nil, clipBatch: String? = nil) async throws {
        let items = FileSender.collect(urls)
        guard !items.isEmpty else { return }
        if let group { tagTransfer(transferID, group: group) }
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let batch = UUID().uuidString.lowercased()
        if clipBatch == nil { await report(transferID, peer, .outgoing, .started(files: items.count, bytes: total), urls: urls) }
        let done = Counter() // potwierdzone pliki (od początku listy)
        var attempt = 0
        while true {
            do {
                let start = done.value
                let confirmedBytes = items.prefix(start).reduce(Int64(0)) { $0 + $1.size }
                try await sendBatch(Array(items[start...]), batch: batch, alreadySent: confirmedBytes,
                                    peer: peer, host: host, port: port, transferID: transferID, confirmed: done, dragBatch: dragBatch,
                                    group: group, clipBatch: clipBatch)
                if clipBatch == nil { await report(transferID, peer, .outgoing, .progress(bytes: total)) }
                if clipBatch == nil { await report(transferID, peer, .outgoing, .finished(urls)) }
                return
            } catch let error as FerryError where error.isTransient && attempt < Self.retryDelays.count {
                if clipBatch == nil { await report(transferID, peer, .outgoing, .retrying(attempt: attempt + 1)) }
                try? await Task.sleep(nanoseconds: UInt64(Self.retryDelays[attempt] * 1_000_000_000))
                attempt += 1
            } catch {
                if clipBatch == nil { await report(transferID, peer, .outgoing, .failed(error.localizedDescription)) }
                throw error
            }
        }
    }

    /// Jedno połączenie: wysyła pliki po kolei. `confirmed` rośnie po każdym potwierdzonym pliku — przy błędzie
    /// w połowie wiadomo, od którego pliku wznowić.
    private func sendBatch(_ items: [FileSender.Item], batch: String, alreadySent: Int64, peer: PairedPeer, host: String, port: UInt16,
                           transferID: UUID, confirmed: Counter, dragBatch: String? = nil, group: String? = nil,
                           clipBatch: String? = nil) async throws {
        let session = try await openSession(to: peer, host: host, port: port)
        defer { session.channel.close() }
        let channel = session.channel
        let resume = session.has(Caps.resume)
        channel.channel.setTimeout(30)
        var announce: [String: Any] = ["t": "files", "count": items.count, "bytes": items.reduce(Int64(0)) { $0 + $1.size }]
        if resume { announce["batch"] = batch }
        if let dragBatch, session.has(Caps.kvmDrag) { announce["drag"] = dragBatch }
        if let group, session.has(Caps.group) { announce["group"] = group }
        if let clipBatch {
            guard session.has(Caps.clipFiles) else { throw FerryError.remote(code: "unsupported", message: nil) }
            announce["clip"] = clipBatch
        }
        try await channel.send(announce)
        _ = try await channel.expectReply("ok", timeout: Self.replyTimeout)
        var sent = alreadySent
        var lastReport = Date.distantPast
        let pipeline = session.has(Caps.pipeline)
        /// Pliki z potoku, na których `ok` jeszcze czekamy (odpowiedzi przychodzą po kolei).
        var pending = 0
        func drain() async throws {
            channel.channel.setTimeout(60)
            while pending > 0 {
                _ = try await channel.expect("ok")
                pending -= 1
                confirmed.increment()
            }
        }
        for item in items {
            let pipelined = pipeline && item.size <= Self.pipelineMaxSize
            // Duży plik czeka na `offset` — najpierw odbieramy zaległe `ok`, żeby odpowiedzi się nie pomieszały.
            if !pipelined { try await drain() }
            var header: [String: Any] = ["t": "file", "name": item.relativePath, "size": item.size]
            if resume { header["key"] = item.resumeKey(senderID: identity.id) }
            if pipelined { header["nowait"] = true }
            try await channel.send(header)
            var skip: Int64 = 0
            if resume, !pipelined {
                let reply = try await channel.expect("offset")
                skip = min(max((reply["bytes"] as? NSNumber)?.int64Value ?? 0, 0), item.size)
            }
            let handle = try FileHandle(forReadingFrom: item.url)
            defer { try? handle.close() }
            var hasher = SHA256()
            var remaining = item.size
            // Część, którą odbiorca już ma: tylko do sumy kontrolnej.
            var toSkip = skip
            while toSkip > 0 {
                let data = try handle.read(upToCount: Int(min(Int64(1 << 20), toSkip))) ?? Data()
                guard !data.isEmpty else { throw FerryError.protocolViolation("plik się zmienił w trakcie wysyłania") }
                hasher.update(data: data)
                toSkip -= Int64(data.count)
            }
            remaining -= skip
            sent += skip
            while remaining > 0 {
                let data = try handle.read(upToCount: Int(min(Int64(Self.chunkSize), remaining))) ?? Data()
                guard !data.isEmpty else { throw FerryError.protocolViolation("plik się zmienił w trakcie wysyłania") }
                hasher.update(data: data)
                channel.channel.setTimeout(30)
                try await channel.send(chunk: data)
                remaining -= Int64(data.count)
                sent += Int64(data.count)
                testBytesOnWire += Int64(data.count)
                if let limit = testDropAfterBytes, testBytesOnWire >= limit {
                    testDropAfterBytes = nil
                    channel.close()
                }
                if Date().timeIntervalSince(lastReport) > 0.15 {
                    lastReport = Date()
                    if clipBatch == nil { await report(transferID, peer, .outgoing, .progress(bytes: sent)) }
                }
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            try await channel.send(["t": "file-end", "sha256": digest])
            if pipelined {
                pending += 1
                if pending >= Self.pipelineWindow { try await drain() }
            } else {
                channel.channel.setTimeout(60)
                _ = try await channel.expect("ok")
                confirmed.increment()
            }
        }
        try await drain()
        try? await channel.send(["t": "bye"])
    }

    private func report(_ id: UUID, _ peer: PairedPeer, _ direction: TransferUpdate.Direction, _ phase: TransferUpdate.Phase,
                        urls: [URL] = []) async {
        let update = TransferUpdate(id: id, peerName: peer.name, direction: direction, phase: phase, peerID: peer.id, urls: urls,
                                    groupID: transferGroup(id))
        await MainActor.run { delegate?.node(self, transfer: update) }
    }
}

/// Licznik współdzielony między próbami wysyłania.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return current }
    func increment() { lock.lock(); current += 1; lock.unlock() }
}

/// Odbiór obrazka ze schowka (PROTOCOL 6.2).
final class ImageReceiver {
    private let expected: Int64
    private var data = Data()

    init(expected: Int64) {
        self.expected = expected
        data.reserveCapacity(Int(expected))
    }

    func append(_ chunk: Data) throws {
        guard Int64(data.count + chunk.count) <= expected else { throw FerryError.protocolViolation("za dużo danych") }
        data.append(chunk)
    }

    /// PNG, jeśli rozmiar i suma się zgadzają.
    func finish(sha256: String) -> Data? {
        guard Int64(data.count) == expected, FerryCrypto.sha256Hex(data) == sha256.lowercased() else { return nil }
        return data
    }
}
