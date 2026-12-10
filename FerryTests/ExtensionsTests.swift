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
