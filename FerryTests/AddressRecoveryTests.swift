import XCTest
@testable import Ferry

/// Odzyskiwanie łączności po zmianie adresu (zgłoszenie: „połączony”, a podgląd kończy się błędem połączenia).
final class AddressRecoveryTests: XCTestCase {
    typealias A = PeerAddresses.Address

    func testCandidateOrder() {
        let book = PeerAddresses()
        let now = Date()
        book.note("pc", host: "10.0.0.5", port: 47800, source: .beacon, at: now.addingTimeInterval(-3))
        book.note("pc", host: "192.168.1.9", port: 47800, source: .beacon, at: now.addingTimeInterval(-1))
        book.note("pc", host: "100.64.0.2", port: 47800, source: .success, at: now.addingTimeInterval(-50))
        let order = book.candidates(for: "pc", preferred: A(host: "10.0.0.5", port: 47800),
                                    manual: A(host: "100.64.0.9", port: 47800), last: A(host: "10.9.9.9", port: 47800), now: now)
        // Wskazany pierwszy, potem sprawdzony, świeże rozgłoszenia (najnowsze), ręczny, ostatni.
        XCTAssertEqual(order.map(\.host), ["10.0.0.5", "100.64.0.2", "192.168.1.9", "100.64.0.9", "10.9.9.9"])
        // Wskazany adres, który przed chwilą zawiódł, idzie na koniec.
        book.noteFailure("pc", host: "10.0.0.5", port: 47800, at: now)
        let after = book.candidates(for: "pc", preferred: A(host: "10.0.0.5", port: 47800), now: now)
        XCTAssertEqual(after.first?.host, "100.64.0.2")
        XCTAssertEqual(after.last?.host, "10.0.0.5")
        // Stare rozgłoszenie (sprzed 2 min) za świeżymi.
        let later = book.candidates(for: "pc", preferred: nil, now: now.addingTimeInterval(PeerAddresses.freshness + 10))
        XCTAssertLessThanOrEqual(later.count, PeerAddresses.maxCandidates)
    }

    func testUnreachableUntilSuccess() {
        let book = PeerAddresses()
        let now = Date()
        XCTAssertFalse(book.isUnreachable("pc", now: now))
        book.noteAllFailed("pc", at: now)
        XCTAssertTrue(book.isUnreachable("pc", now: now.addingTimeInterval(1)), "Stan „w sieci, ale nie można się połączyć”")
        XCTAssertFalse(book.isUnreachable("pc", now: now.addingTimeInterval(120)), "Wygasa po minucie")
        book.note("pc", host: "10.0.0.5", port: 47800, source: .success, at: now.addingTimeInterval(2))
        XCTAssertFalse(book.isUnreachable("pc", now: now.addingTimeInterval(3)), "Udane połączenie kasuje stan")
    }

    func testConnectFailureClassified() async throws {
        // Nikt nie słucha na porcie: odmowa (Ferry zamknięty / zapora), a nie ogólny błąd.
        let port: UInt16 = 1  // port systemowy, zawsze zamknięty dla zwykłego użytkownika
        do {
            _ = try await FrameChannel.connect(host: "127.0.0.1", port: port, timeout: 3)
            XCTFail("Nie powinno się połączyć")
        } catch {
            XCTAssertEqual(error as? FerryError, .unreachable)
        }
        XCTAssertEqual(ConnectDiagnostics.take(host: "127.0.0.1", port: port), .refused)
        XCTAssertTrue(ConnectFailure.refused.advice.contains("zapora"))
        let book = PeerAddresses()
        book.noteFailure("pc", host: "127.0.0.1", port: port, reason: .timeout)
        XCTAssertEqual(book.failureReason("pc"), .timeout)
        book.note("pc", host: "127.0.0.1", port: 47800, source: .success)
        XCTAssertNil(book.failureReason("pc"), "Udane połączenie kasuje przyczynę")
    }

    // MARK: Prawdziwe węzły

    private var root: URL!
    private var nodes: [FerryNode] = []
    private static var nextPort: UInt16 = 53800

    @MainActor
    private func node(_ id: String, _ name: String, delegate: TestDelegate) throws -> FerryNode {
        let node = FerryNode(identity: LocalIdentity(id: id, name: name), store: PeerStore(directory: root.appending(path: id)),
                             downloads: root.appending(path: "\(id)-dl"))
        node.delegate = delegate
        try node.start(preferredPort: Self.nextPort, attempts: 30)
        Self.nextPort = node.port + 1
        nodes.append(node)
        return node
    }

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-addr-\(UUID().uuidString)")
    }

    override func tearDown() {
        nodes.forEach { $0.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testOperationRecoversFromStaleAddress() async throws {
        let (da, db) = (TestDelegate(), TestDelegate())
        let a = try node("aaaa", "Mac", delegate: da), b = try node("bbbb", "PC", delegate: db)
        let peerB = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        // Aplikacja ma stary adres (nikt tam nie słucha), a nowy zna tylko z rozgłoszenia — operacja i tak się udaje.
        let stalePort = Self.nextPort + 50
        a.addresses.note("bbbb", host: "127.0.0.1", port: b.port, source: .beacon)
        try await a.sendClipboard("po zmianie adresu", to: peerB, host: "127.0.0.1", port: stalePort)
        for _ in 0..<100 where !db.clips.contains("po zmianie adresu") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(db.clips.contains("po zmianie adresu"))
        XCTAssertFalse(a.addresses.isUnreachable("bbbb"))
        // Następna operacja od razu idzie pod działający adres (stary odsunięty na koniec).
        XCTAssertEqual(a.addresses.candidates(for: "bbbb", preferred: .init(host: "127.0.0.1", port: stalePort)).first?.port, b.port)
    }

    @MainActor
    func testStaleAddressNowBelongsToOtherFerry() async throws {
        let (da, db, dc) = (TestDelegate(), TestDelegate(), TestDelegate())
        let a = try node("aaaa", "Mac", delegate: da), b = try node("bbbb", "PC", delegate: db)
        let stranger = try node("cccc", "Obcy", delegate: dc)
        let peerB = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        // Pod starym adresem PC słucha teraz obce Ferry — nie zostanie użyte, operacja trafia do właściwego PC.
        a.addresses.note("bbbb", host: "127.0.0.1", port: b.port, source: .beacon)
        try await a.sendClipboard("do właściwego", to: peerB, host: "127.0.0.1", port: stranger.port)
        for _ in 0..<100 where !db.clips.contains("do właściwego") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(db.clips.contains("do właściwego"))
        XCTAssertTrue(dc.clips.isEmpty, "Obce urządzenie nic nie dostało")
    }

    @MainActor
    func testListenerComesBackAfterFailure() async throws {
        let (da, db) = (TestDelegate(), TestDelegate())
        let a = try node("aaaa", "Mac", delegate: da), b = try node("bbbb", "PC", delegate: db)
        let peerB = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        // Nasłuch B pada (jak po zmianie sieci) — sprawdzanie co kilka sekund uruchamia go ponownie na tym samym porcie.
        let port = b.port
        b.breakListenerForTests()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(b.ensureListening(), "Wykryte: nasłuch nie działa")
        var delivered = false
        for _ in 0..<40 where !delivered {
            try await Task.sleep(nanoseconds: 150_000_000)
            delivered = (try? await a.sendClipboard("po awarii nasłuchu", to: peerB, host: "127.0.0.1", port: port)) != nil
        }
        XCTAssertTrue(delivered, "B znowu przyjmuje połączenia")
        XCTAssertEqual(b.port, port, "Ten sam port (jest w rozgłoszeniach)")
        XCTAssertTrue(b.ensureListening())
    }

    @MainActor
    func testAllAddressesDeadReportsUnreachable() async throws {
        let (da, db) = (TestDelegate(), TestDelegate())
        let a = try node("aaaa", "Mac", delegate: da), b = try node("bbbb", "PC", delegate: db)
        let peerB = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        b.stop()
        a.addresses.forget("bbbb")
        do {
            try await a.sendClipboard("x", to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Nikt nie słucha")
        } catch {
            XCTAssertTrue((error as? FerryError)?.isTransient == true, "Błąd sieci (nie parowania): \(error)")
        }
        XCTAssertTrue(a.addresses.isUnreachable("bbbb"), "Status: w sieci, ale nie można się połączyć")
    }
}
