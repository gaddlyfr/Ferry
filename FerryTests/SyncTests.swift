import XCTest
@testable import Ferry

/// Folder synchronizowany (PROTOCOL 6.3): planer i prawdziwe rundy między dwoma węzłami.
final class SyncTests: XCTestCase {
    override func setUp() {
        Trash.move = { try? FileManager.default.removeItem(at: $0) } // testy nie zostawiają nic w Koszu
    }

    func testUnreadableFileIsNotTreatedAsDeleted() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-skip-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "zamknięty").path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "b.txt").path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root.appending(path: "zamknięty"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "a.txt"))
        try Data("b".utf8).write(to: root.appending(path: "b.txt"))
        try Data("c".utf8).write(to: root.appending(path: "zamknięty/c.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appending(path: "b.txt").path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.appending(path: "zamknięty").path)
        let folder = SyncFolder(root: root)
        let local = folder.scan()
        XCTAssertEqual(Set(local.keys), ["a.txt"])
        XCTAssertEqual(folder.skipped, ["b.txt", "zamknięty/"])
        let base = ["a.txt": local["a.txt"]!.sha256, "b.txt": "x", "zamknięty/c.txt": "y"]
        let actions = SyncPlanner.withoutSkipped(SyncPlanner.plan(local: local.mapValues(\.sha256), remote: base, base: base), skipped: folder.skipped)
        XCTAssertEqual(actions, [], "nieczytelne pliki nie mogą zostać usunięte po drugiej stronie")
        let newBase = SyncPlanner.base(local: local.mapValues(\.sha256), remote: base, previous: base, skipped: folder.skipped)
        XCTAssertEqual(newBase, base)
    }

    func testVanishedFolderRestoresInsteadOfDeleting() {
        let base = Dictionary(uniqueKeysWithValues: (0..<6).map { ("plik\($0).txt", "h\($0)") })
        // Mój folder pusty (zniknął) → pliki wracają do mnie, nic nie znika po drugiej stronie.
        let mine = SyncPlanner.protectVanishedFolder(SyncPlanner.plan(local: [:], remote: base, base: base), local: [:], remote: base, base: base)
        XCTAssertEqual(mine.count, 6)
        XCTAssertTrue(mine.allSatisfy { if case .pull = $0 { true } else { false } })
        // Folder po drugiej stronie pusty → moje pliki idą tam, u mnie nic nie znika.
        let theirs = SyncPlanner.protectVanishedFolder(SyncPlanner.plan(local: base, remote: [:], base: base), local: base, remote: [:], base: base)
        XCTAssertTrue(theirs.allSatisfy { if case .push = $0 { true } else { false } })
        // Usunięcie części plików (folder nie jest pusty) — zwykłe usuwanie.
        var some = base
        some.removeValue(forKey: "plik0.txt")
        let partial = SyncPlanner.protectVanishedFolder(SyncPlanner.plan(local: some, remote: base, base: base), local: some, remote: base, base: base)
        XCTAssertEqual(partial, [.deleteRemote("plik0.txt")])
        // Mało plików w bazie — usunięcie wszystkiego jest możliwe celowo.
        let small = ["a.txt": "1"]
        XCTAssertEqual(SyncPlanner.protectVanishedFolder(SyncPlanner.plan(local: [:], remote: small, base: small), local: [:], remote: small, base: small),
                       [.deleteRemote("a.txt")])
    }

    func testPlannerCases() {
        let base = ["same": "1", "delL": "1", "delR": "1", "chgL": "1", "chgR": "1", "both": "1"]
        let local = ["same": "1", "newL": "x", "delR": "1", "chgL": "2", "chgR": "1", "both": "2", "dupe": "9"]
        let remote = ["same": "1", "newR": "y", "delL": "1", "chgL": "1", "chgR": "3", "both": "3", "dupe": "9"]
        let plan = SyncPlanner.plan(local: local, remote: remote, base: base)
        XCTAssertEqual(Set(plan), [
            .push("newL"), .pull("newR"),
            .deleteLocal("delR"), .deleteRemote("delL"),
            .push("chgL"), .pull("chgR"), .conflict("both"),
        ])
        XCTAssertEqual(SyncPlanner.base(local: ["a": "1", "b": "2"], remote: ["a": "1", "b": "3"]), ["a": "1"])
        XCTAssertEqual(SyncPlanner.conflictName("Dokumenty/raport.pdf", device: "PC Ani"), "Dokumenty/raport (konflikt PC Ani).pdf")
        XCTAssertEqual(SyncPlanner.conflictName("notatki", device: "Mac"), "notatki (konflikt Mac)")
    }

    func testFolderRejectsUnsafePaths() {
        let folder = SyncFolder(root: URL(fileURLWithPath: "/tmp/x"))
        XCTAssertNil(folder.url(for: "../etc/passwd"))
        XCTAssertNil(folder.url(for: ".ukryty"))
        XCTAssertNil(folder.url(for: "a/~$tymczasowy.docx"))
        XCTAssertNotNil(folder.url(for: "a/b.txt"))
    }

    private var root: URL!
    private var a: FerryNode!
    private var b: FerryNode!
    private var delegateA: TestDelegate!
    private var delegateB: TestDelegate!
    private var folderA: SyncFolder!
    private var folderB: SyncFolder!
    private static var nextPort: UInt16 = 52800

    @MainActor
    private func makeNodes() async throws -> PairedPeer {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-sync-\(UUID().uuidString)")
        a = FerryNode(identity: LocalIdentity(id: "aaaa", name: "Mac"), store: PeerStore(directory: root.appending(path: "A")),
                      downloads: root.appending(path: "A-dl"))
        b = FerryNode(identity: LocalIdentity(id: "bbbb", name: "PC", platform: "windows"),
                      store: PeerStore(directory: root.appending(path: "B")), downloads: root.appending(path: "B-dl"))
        delegateA = TestDelegate()
        delegateB = TestDelegate()
        folderA = SyncFolder(root: root.appending(path: "SyncA"))
        folderB = SyncFolder(root: root.appending(path: "SyncB"))
        delegateA.syncFolder = folderA
        delegateB.syncFolder = folderB
        a.delegate = delegateA
        b.delegate = delegateB
        try a.start(preferredPort: Self.nextPort, attempts: 20)
        try b.start(preferredPort: a.port + 1, attempts: 20)
        Self.nextPort = b.port + 1
        let peer = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        return peer
    }

    override func tearDownWithError() throws {
        a?.stop()
        b?.stop()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func write(_ text: String, _ path: String, in folder: SyncFolder) throws {
        let url = folder.root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ path: String, in folder: SyncFolder) -> String? {
        (try? Data(contentsOf: folder.root.appending(path: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    @MainActor
    func testRoundsAddChangeDeleteAndConflict() async throws {
        let peerB = try await makeNodes()
        try write("z Maca", "mac.txt", in: folderA)
        try write("z PC", "Folder/pc.txt", in: folderB)
        let big = String(repeating: "x", count: 600 * 1024)
        try write(big, "duzy.txt", in: folderB)

        // 1. Dodane po obu stronach.
        var (base, report) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: [:])
        XCTAssertEqual(read("Folder/pc.txt", in: folderA), "z PC")
        XCTAssertEqual(read("duzy.txt", in: folderA), big)
        XCTAssertEqual(read("mac.txt", in: folderB), "z Maca")
        XCTAssertEqual(report.pulled, 2)
        XCTAssertEqual(report.pushed, 1)
        XCTAssertEqual(base.count, 3)
        XCTAssertEqual(folderA.scan()["Folder/pc.txt"]?.mtime ?? 0, folderB.scan()["Folder/pc.txt"]?.mtime ?? 1, accuracy: 0.01,
                       "Czas modyfikacji zachowany")

        // 2. Zmiana po stronie PC, usunięcie po stronie Maca.
        try write("zmienione na PC", "mac.txt", in: folderB)
        folderA.delete("Folder/pc.txt")
        (base, report) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertEqual(read("mac.txt", in: folderA), "zmienione na PC")
        XCTAssertNil(read("Folder/pc.txt", in: folderB), "Usunięte też na PC")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderB.root.appending(path: "Folder").path), "Pusty folder znika")

        // 3. Konflikt: zmiana po obu stronach.
        try write("wersja Maca", "mac.txt", in: folderA)
        try write("wersja PC", "mac.txt", in: folderB)
        (base, report) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertEqual(report.conflicts, 1)
        XCTAssertEqual(read("mac.txt", in: folderA), "wersja PC")
        XCTAssertEqual(read("mac (konflikt Mac).txt", in: folderA), "wersja Maca")
        XCTAssertEqual(read("mac (konflikt Mac).txt", in: folderB), "wersja Maca")
        XCTAssertEqual(Set(folderA.scan().keys), Set(folderB.scan().keys))

        // 4. Nic się nie zmieniło — pusta runda.
        (_, report) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertTrue(report.isEmpty)
    }

    @MainActor
    func testApprovalBothSides() async throws {
        let peerB = try await makeNodes()
        try write("Mac", "wspolny.txt", in: folderA)
        var (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: [:])

        // Prowadzący (Mac): zmiana z PC nadpisałaby mój plik — najpierw pytanie bez połączenia.
        try write("PC zmienił", "wspolny.txt", in: folderB)
        do {
            _ = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base, approval: { _ in nil })
            XCTFail("Potrzebna decyzja")
        } catch let needs as FerryNode.SyncNeedsApproval {
            XCTAssertEqual(needs.actions, [.pull("wspolny.txt")])
        }
        XCTAssertEqual(read("wspolny.txt", in: folderA), "Mac", "Nic nie zmienione przed decyzją")
        // Odmowa: moja wersja zostaje i idzie na PC.
        (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base, approval: { _ in false })
        XCTAssertEqual(read("wspolny.txt", in: folderA), "Mac")
        XCTAssertEqual(read("wspolny.txt", in: folderB), "Mac")
        // Zgoda: zmiana z PC przychodzi.
        try write("PC drugi raz", "wspolny.txt", in: folderB)
        (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base, approval: { _ in true })
        XCTAssertEqual(read("wspolny.txt", in: folderA), "PC drugi raz")

        // Strona nieprowadząca (PC) odmawia: jej plik nie jest nadpisany ani usunięty.
        delegateB.approveSync = false
        try write("Mac zmienił", "wspolny.txt", in: folderA)
        (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertEqual(read("wspolny.txt", in: folderB), "PC drugi raz")
        try write("do usunięcia", "drugi.txt", in: folderA)
        delegateB.approveSync = nil
        (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        delegateB.approveSync = false
        folderA.delete("drugi.txt")
        (base, _) = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertEqual(read("drugi.txt", in: folderB), "do usunięcia", "Usunięcie odrzucone")
        // Następna runda (już bez odmowy): odrzucone usunięcie wraca na Maca, odrzucona zmiana daje konflikt z obiema wersjami.
        delegateB.approveSync = nil
        _ = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: base)
        XCTAssertEqual(read("drugi.txt", in: folderA), "do usunięcia")
        XCTAssertEqual(Set(folderA.scan().keys), Set(folderB.scan().keys))
    }

    func testLegacyContentsMoveIntoDeviceFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appending(path: "Zdjęcia"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appending(path: "a.txt"))
        try Data("b".utf8).write(to: root.appending(path: "Zdjęcia/b.jpg"))
        try Data("x".utf8).write(to: root.appending(path: ".DS_Store"))
        let target = root.appending(path: "PC")
        FerryModel.moveLegacySyncContents(root: root, into: target)
        XCTAssertEqual(try String(contentsOf: target.appending(path: "a.txt"), encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: target.appending(path: "Zdjęcia/b.jpg"), encoding: .utf8), "b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "a.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: ".DS_Store").path))
        // Drugie wywołanie nic nie psuje (nic nie nadpisuje, nie przenosi folderu samego w siebie).
        FerryModel.moveLegacySyncContents(root: root, into: target)
        XCTAssertEqual(try String(contentsOf: target.appending(path: "a.txt"), encoding: .utf8), "a")
    }

    func testRiskyAndKeepLocal() {
        let actions: [SyncAction] = [.pull("nowy.txt"), .pull("moj.txt"), .deleteLocal("stary.txt"), .push("a.txt"), .deleteRemote("b.txt")]
        let local: Set<String> = ["moj.txt", "stary.txt", "a.txt"]
        XCTAssertEqual(SyncPlanner.risky(actions, local: local), [.pull("moj.txt"), .deleteLocal("stary.txt")])
        XCTAssertEqual(SyncPlanner.keepLocal(actions, local: local),
                       [.pull("nowy.txt"), .push("moj.txt"), .push("stary.txt"), .push("a.txt"), .deleteRemote("b.txt")])
    }

    @MainActor
    func testDisabledOnOtherSide() async throws {
        let peerB = try await makeNodes()
        delegateB.syncFolder = nil
        do {
            _ = try await a.syncRound(with: peerB, host: "127.0.0.1", port: b.port, folder: folderA, base: [:])
            XCTFail("Druga strona nie wybrała synchronizacji")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    @MainActor
    func testPoke() async throws {
        let peerB = try await makeNodes()
        let peerA = try XCTUnwrap(b.store.peer("aaaa"))
        try await b.pokeSync(peerA, host: "127.0.0.1", port: a.port)
        XCTAssertEqual(delegateA.pokes, 1)
        _ = peerB
    }
}
