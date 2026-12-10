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
