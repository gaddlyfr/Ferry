import XCTest
@testable import Ferry

/// Wznawianie przesyłania (PROTOCOL 6.1) i zgodność z wersją 1.0 (bez rozszerzeń).
final class ResumeTests: XCTestCase {
    private var root: URL!
    private var a: FerryNode!
    private var b: FerryNode!
    private var delegateA: TestDelegate!
    private var delegateB: TestDelegate!
    private static var nextPort: UInt16 = 51800

    @MainActor
    private func makeNodes(bCaps: Set<String> = Caps.all) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-resume-\(UUID().uuidString)")
        a = FerryNode(identity: LocalIdentity(id: "aaaa", name: "Mac A"), store: PeerStore(directory: root.appending(path: "A")),
                      downloads: root.appending(path: "A-dl"))
        b = FerryNode(identity: LocalIdentity(id: "bbbb", name: "PC B", platform: "windows", caps: bCaps),
                      store: PeerStore(directory: root.appending(path: "B")), downloads: root.appending(path: "B-dl"))
        delegateA = TestDelegate()
        delegateB = TestDelegate()
        a.delegate = delegateA
        b.delegate = delegateB
        try a.start(preferredPort: Self.nextPort, attempts: 20)
        try b.start(preferredPort: a.port + 1, attempts: 20)
        Self.nextPort = b.port + 1
        FerryNode.retryDelays = [0.2, 0.2, 0.2]
    }

    override func tearDownWithError() throws {
        a?.stop()
        b?.stop()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func pair() async throws -> PairedPeer {
        let peer = try await a.pair(host: "127.0.0.1", port: b.port)
        for _ in 0..<100 where b.store.peer("aaaa") == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        return peer
    }

    @MainActor
    func testInterruptedTransferResumesWithoutResending() async throws {
        try makeNodes()
        let peerB = try await pair()
        let src = root.appending(path: "src")
        try FileManager.default.createDirectory(at: src.appending(path: "Projekt"), withIntermediateDirectories: true)
        let big = Data((0..<(3 * 1024 * 1024)).map { UInt8(($0 * 31) % 256) })
        try big.write(to: src.appending(path: "Projekt/film.bin"))
        try Data("koniec".utf8).write(to: src.appending(path: "Projekt/z.txt"))

        a.testDropAfterBytes = 1024 * 1024 // zerwanie po 1 MiB
        try await a.sendFiles([src.appending(path: "Projekt")], to: peerB, host: "127.0.0.1", port: b.port)

        let dl = root.appending(path: "B-dl")
        XCTAssertEqual(try Data(contentsOf: dl.appending(path: "Projekt/film.bin")), big, "Plik cały i poprawny")
        XCTAssertEqual(try String(contentsOf: dl.appending(path: "Projekt/z.txt"), encoding: .utf8), "koniec")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl.appending(path: "Projekt (1)").path), "Wznowienie trafia do tego samego folderu")
        XCTAssertLessThan(a.testBytesOnWire, Int64(big.count) + 1024 * 1024 / 2, "Druga próba nie wysyła całego pliku od nowa")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dl.appending(path: "Projekt").path).filter { $0.hasSuffix(".part") }
        XCTAssertEqual(leftovers, [])
    }

    @MainActor
    func testOldPeerWithoutExtensionsStillReceivesFiles() async throws {
        try makeNodes(bCaps: []) // jak Ferry 1.0
        let peerB = try await pair()
        let file = root.appending(path: "a.txt")
        try Data("stara wersja".utf8).write(to: file)
        try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(try String(contentsOf: root.appending(path: "B-dl/a.txt"), encoding: .utf8), "stara wersja")
        try await a.sendClipboard("tekst", to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.clips, ["tekst"])
        do {
            try await a.sendClipboard(.image(Data([1, 2, 3])), to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Stara wersja nie zna obrazków")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "unsupported", message: nil))
        }
    }

    @MainActor
    func testClipboardImage() async throws {
        try makeNodes()
        let peerB = try await pair()
        let png = Data((0..<(700 * 1024)).map { UInt8($0 % 199) }) // > 2 kawałki
        try await a.sendClipboard(.image(png), to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.images, [png])
    }

    func testStalePartialsAreRemoved() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ferry-stale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let old = dir.appending(path: ".ferry-0123456789abcdef0123456789abcdef.part")
        let fresh = dir.appending(path: ".ferry-fedcba9876543210fedcba9876543210.part")
        try Data([1]).write(to: old)
        try Data([2]).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 3600)], ofItemAtPath: old.path)
        FileReceiver.removeStalePartials(in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testSpeedSmoothing() {
        var transfer = Transfer(id: UUID(), peerName: "x", incoming: false, totalBytes: 10_000_000)
        let start = Date()
        transfer.update(bytes: 0, now: start)
        transfer.update(bytes: 1_000_000, now: start.addingTimeInterval(1))
        XCTAssertEqual(transfer.bytesPerSecond, 1_000_000, accuracy: 1)
        transfer.update(bytes: 3_000_000, now: start.addingTimeInterval(2))
        XCTAssertEqual(transfer.bytesPerSecond, 1_300_000, accuracy: 1)
        XCTAssertEqual(transfer.remaining ?? 0, 7_000_000 / 1_300_000, accuracy: 0.01)
    }
}
