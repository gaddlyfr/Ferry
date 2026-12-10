import XCTest
@testable import Ferry

/// Rozszerzenia 1.4 (PROTOCOL 7) przez localhost.
extension LoopbackTests {
    @MainActor
    func testIdentifyFindsPairedDeviceByAddress() async throws {
        _ = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let found = await a.identify(host: "127.0.0.1", port: b.port)
        XCTAssertEqual(found?.id, "bbbb")
        XCTAssertEqual(a.store.peer("bbbb")?.lastPort, b.port)

        // Urządzenie niesparowane i pusty port → nil.
        b.store.remove("aaaa")
        let unknown = await a.identify(host: "127.0.0.1", port: b.port)
        XCTAssertNil(unknown)
        let nobody = await a.identify(host: "127.0.0.1", port: 9, timeout: 1)
        XCTAssertNil(nobody)
    }

    @MainActor
    func testManualAddressIsKept() async throws {
        _ = try await pairAB()
        a.store.setManual(id: "bbbb", host: "100.64.1.2", port: 47800)
        a.store.touch(id: "bbbb", name: nil, host: "192.168.1.9", port: 47801)
        let reloaded = PeerStore(directory: root.appending(path: "A")).peer("bbbb")
        XCTAssertEqual(reloaded?.manualHost, "100.64.1.2")
        XCTAssertEqual(reloaded?.manualPort, 47800)
        XCTAssertEqual(reloaded?.lastHost, "192.168.1.9")
        a.store.setManual(id: "bbbb", host: nil, port: 1)
        XCTAssertNil(a.store.peer("bbbb")?.manualPort)
    }
}

extension LoopbackTests {
    @MainActor
    func testStatus() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        do {
            _ = try await a.status(of: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Udostępnianie stanu wyłączone")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
        delegateB.status = PeerStatus(battery: 0.42, charging: true, cpu: 0.125, ram: 0.5, diskFree: 1000, diskTotal: 5000, uptime: 90000)
        let status = try await a.status(of: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(status, delegateB.status)
        XCTAssertTrue(status.summary.hasPrefix("⚡42% · CPU 13% · RAM 50%"), status.summary)

        // Bez baterii pola nie ma.
        XCTAssertNil(PeerStatus(cpu: 0.1).json["battery"])
        XCTAssertNil(PeerStatus(json: PeerStatus(cpu: 0.1).json).battery)
    }

    func testSystemStatusReadsThisMac() {
        let status = SystemStatus.read()
        XCTAssertGreaterThan(status.diskTotal, 0)
        XCTAssertGreaterThan(status.ram, 0)
        XCTAssertGreaterThan(status.uptime, 0)
    }
}

extension LoopbackTests {
    @MainActor
    func testClipboardOnDemand() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        for (pull, code) in [(ClipboardPull.disabled, "disabled"), (.empty, "empty")] {
            delegateB.pull = pull
            do {
                _ = try await a.clipboard(of: peerB, host: "127.0.0.1", port: b.port)
                XCTFail(code)
            } catch {
                XCTAssertEqual(error as? FerryError, .remote(code: code, message: nil))
            }
        }
        delegateB.pull = .content(.text("ze schowka B ✅"))
        let text = try await a.clipboard(of: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(text, .text("ze schowka B ✅"))

        let png = Data((0..<600_000).map { UInt8($0 % 251) }) // > 2 kawałki
        delegateB.pull = .content(.image(png))
        let image = try await a.clipboard(of: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(image, .image(png))
        XCTAssertEqual(delegateA.clips, [], "Pobranie nie zapisuje niczego w schowku odbiorcy przez delegata")
    }
}

extension LoopbackTests {
    @MainActor
    func testGuestSendsFilesOnlyWhenAllowed() async throws {
        let file = root.appending(path: "od-gościa.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("cześć".utf8).write(to: file)
        let guestB = PairedPeer.guest(id: "bbbb", name: "PC B", platform: "windows")
        do {
            try await a.sendFiles([file], to: guestB, host: "127.0.0.1", port: b.port)
            XCTFail("Tryb gościa wyłączony")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "guest-off", message: nil))
        }

        b.guestAllowed = { true }
        delegateB.filesEnabled = false // gość nie zależy od „Odbieraj pliki”
        try await a.sendFiles([file], to: guestB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(try String(contentsOf: root.appending(path: "B-dl/od-gościa.txt"), encoding: .utf8), "cześć")
        XCTAssertNil(b.store.peer("aaaa"), "Gość nie zostaje zapisany")
        XCTAssertNil(a.store.peer("bbbb"))

        // Poza plikami gość nie może nic.
        do {
            try await a.sendClipboard("x", to: guestB, host: "127.0.0.1", port: b.port)
            XCTFail("Schowek od gościa")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "not-paired", message: nil))
        }
        XCTAssertEqual(delegateB.clips, [])
    }

    func testBeaconGuestFlag() throws {
        let identity = LocalIdentity(id: "abc", name: "Mac")
        let off = Beacon.payload(identity: identity, port: 47800)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: off) as? [String: Any])
        XCTAssertNil(json["guest"], "Bez trybu gościa rozgłoszenie jak w 1.0")
        XCTAssertEqual(Beacon.parse(off, host: "1.2.3.4")?.guest, false)
        let on = Beacon.payload(identity: identity, port: 47800, guest: true)
        XCTAssertEqual(Beacon.parse(on, host: "1.2.3.4")?.guest, true)
    }
}

final class HistoryTests: XCTestCase {
    @MainActor
    func testHistoryKeepsNewest200AndPersists() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ferry-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = TransferHistory(directory: dir)
        for i in 0..<205 {
            history.add(HistoryEntry(id: UUID(), date: Date(), peerID: "pc", peerName: "PC", incoming: i % 2 == 0, files: 1, bytes: Int64(i),
                                     paths: ["/tmp/\(i).txt"], ok: true, error: nil, seconds: 1))
        }
        XCTAssertEqual(history.all.count, 200)
        XCTAssertEqual(history.all.first?.bytes, 204, "Najnowsze pierwsze")
        let reloaded = TransferHistory(directory: dir)
        XCTAssertEqual(reloaded.all.map(\.id), history.all.map(\.id), "Daty zapisane z dokładnością do sekundy")
        let many = HistoryEntry(id: UUID(), date: Date(), peerID: nil, peerName: "PC", incoming: true, files: 5, bytes: 0,
                                paths: ["/a/1", "/a/2", "/a/3", "/a/4", "/a/5"], ok: true, error: nil, seconds: 0)
        XCTAssertEqual(many.names, "1, 2, 3 i 2 więcej")
    }
}

final class SendQueueTests: XCTestCase {
    @MainActor
    func testQueueSurvivesRestartAndSkipsMissingFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ferry-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let kept = dir.appending(path: "zostaje.txt"), gone = dir.appending(path: "znika.txt")
        try Data("a".utf8).write(to: kept)
        try Data("b".utf8).write(to: gone)
        let queue = SendQueue(directory: dir)
        queue.add([kept, gone], for: "pc")
        queue.add([kept], for: "pc")
        queue.add([kept], for: "mac")
        XCTAssertEqual(queue.count(for: "pc"), 2)
        try FileManager.default.removeItem(at: gone)
        let reloaded = SendQueue(directory: dir)
        XCTAssertEqual(reloaded.take("pc").map(\.lastPathComponent), ["zostaje.txt"], "Bez powtórzeń i bez usuniętych")
        XCTAssertTrue(reloaded.items(for: "pc").isEmpty)
        XCTAssertEqual(reloaded.count(for: "mac"), 1)
        reloaded.clear("mac")
        XCTAssertTrue(SendQueue(directory: dir).items(for: "mac").isEmpty)
    }
}
