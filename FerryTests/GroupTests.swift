import CryptoKit
import XCTest
@testable import Ferry

/// Grupy połączeń (PROTOCOL 9): dołączanie PIN-em, limit błędnych PIN-ów, grupy w rozgłoszeniu.
final class GroupTests: XCTestCase {
    // MARK: Kryptografia

    func testSamePINAgreesWrongPINDoesNot() throws {
        let sid = FerryCrypto.randomBytes(64)
        func run(_ pinA: String, _ pinB: String) throws -> (Data, Data) {
            let a = P256.KeyAgreement.PrivateKey(), b = P256.KeyAgreement.PrivateKey()
            let ya = try GroupCrypto.share(secret: a, generator: XCTUnwrap(GroupCrypto.generator(pin: pinA, group: "g", sid: sid)))
            let yb = try GroupCrypto.share(secret: b, generator: XCTUnwrap(GroupCrypto.generator(pin: pinB, group: "g", sid: sid)))
            return (try GroupCrypto.shared(secret: a, theirs: yb), try GroupCrypto.shared(secret: b, theirs: ya))
        }
        let (good1, good2) = try run("123456", "123456")
        XCTAssertEqual(good1, good2)
        let (bad1, bad2) = try run("123456", "123457")
        XCTAssertNotEqual(bad1, bad2)
        // Inna grupa albo inna rozmowa = inny punkt bazowy.
        XCTAssertNotEqual(GroupCrypto.generator(pin: "1234", group: "g", sid: sid)?.rawRepresentation,
                          GroupCrypto.generator(pin: "1234", group: "h", sid: sid)?.rawRepresentation)
        XCTAssertThrowsError(try GroupCrypto.shared(secret: P256.KeyAgreement.PrivateKey(), theirs: Data(count: 5)))
    }

    func testConfirmationAndPIN() {
        let isk = FerryCrypto.randomBytes(32)
        XCTAssertTrue(GroupCrypto.confirms(GroupCrypto.confirmation(isk, client: true), isk: isk, client: true))
        XCTAssertFalse(GroupCrypto.confirms(GroupCrypto.confirmation(isk, client: true), isk: isk, client: false),
                       "Potwierdzenia klienta nie da się odbić jako potwierdzenia serwera")
        XCTAssertEqual(GroupCrypto.normalizePIN(" 123 456 "), "123456")
        XCTAssertNil(GroupCrypto.normalizePIN("12a4"))
        XCTAssertNil(GroupCrypto.normalizePIN("123"))
        XCTAssertNil(GroupCrypto.normalizePIN("١٢٣٤"), "Tylko cyfry ASCII (drugi komputer musi wpisać to samo)")
        XCTAssertEqual(GroupCrypto.randomPIN().count, 6)
    }

    /// Wspólny wektor `testvectors/group.json` (stałe sekrety → stałe wartości) — wzorzec dla wersji Windows.
    func testVector() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "testvectors/group.json")
        let v = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        func hex(_ key: String) throws -> Data {
            let text = try XCTUnwrap(v[key])
            return Data(stride(from: 0, to: text.count, by: 2).map {
                UInt8(text[text.index(text.startIndex, offsetBy: $0)...].prefix(2), radix: 16)!
            })
        }
        let sid = try hex("sid")
        let generator = try XCTUnwrap(GroupCrypto.generator(pin: XCTUnwrap(v["pin"]), group: XCTUnwrap(v["group"]), sid: sid))
        XCTAssertEqual(generator.compressedRepresentation, try hex("generatorCompressed"))
        let a = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("clientSecret"))
        let b = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex("serverSecret"))
        XCTAssertEqual(try GroupCrypto.share(secret: a, generator: generator), try hex("clientY"))
        XCTAssertEqual(try GroupCrypto.share(secret: b, generator: generator), try hex("serverY"))
        let shared = try GroupCrypto.shared(secret: a, theirs: hex("serverY"))
        XCTAssertEqual(shared, try hex("shared"))
        let isk = GroupCrypto.sessionKey(shared: shared, sid: sid, clientKey: try hex("clientKey"), serverKey: try hex("serverKey"),
                                         clientY: try hex("clientY"), serverY: try hex("serverY"))
        XCTAssertEqual(isk, try hex("isk"))
        XCTAssertEqual(GroupCrypto.confirmation(isk, client: true), try hex("clientMac"))
        XCTAssertEqual(GroupCrypto.confirmation(isk, client: false), try hex("serverMac"))
        XCTAssertEqual(GroupCrypto.pairKey(isk, sid: sid), try hex("pairKey"))
    }

    // MARK: Rozgłoszenie

    func testBeaconCarriesGroupsWithoutPIN() throws {
        let identity = LocalIdentity(id: "a", name: "Mac")
        let groups = [AdvertisedGroup(id: "g1", name: "Biuro"), AdvertisedGroup(id: "g2", name: "Dom")]
        let data = Beacon.payload(identity: identity, port: 47800, groups: groups)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("pin"))
        let beacon = try XCTUnwrap(Beacon.parse(data, host: "10.0.0.2"))
        XCTAssertEqual(beacon.groups, groups)
        // Bez grup — rozgłoszenie jak w 1.0.
        let plain = Beacon.payload(identity: identity, port: 47800)
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("groups"))
        // Dużo długich nazw — rozgłoszenie dalej w jednym pakiecie.
        let many = (0..<8).map { _ in AdvertisedGroup(id: UUID().uuidString.lowercased(), name: String(repeating: "ż", count: 40)) }
        let big = Beacon.payload(identity: identity, port: 47800, groups: many)
        XCTAssertLessThanOrEqual(big.count, 1200)
        XCTAssertFalse(try XCTUnwrap(Beacon.parse(big, host: "10.0.0.2")).groups.isEmpty)
    }

    // MARK: Prawdziwe węzły

    private var root: URL!
    private var nodes: [FerryNode] = []
    private static var nextPort: UInt16 = 54800
    private let groupID = "5f1c2a9e-1111-4222-8333-944455556666"

    @MainActor
    private func node(_ id: String, delegate: TestDelegate, group pin: String? = nil) throws -> FerryNode {
        let dir = root.appending(path: id)
        let node = FerryNode(identity: LocalIdentity(id: id, name: id.uppercased()), store: PeerStore(directory: dir),
                             downloads: root.appending(path: "\(id)-dl"))
        let groups = GroupStore(directory: dir)
        if let pin { groups.save(FerryGroup(id: groupID, name: "Biuro", pin: pin)) }
        node.groups = groups
        node.delegate = delegate
        try node.start(preferredPort: Self.nextPort, attempts: 30)
        Self.nextPort = node.port + 1
        nodes.append(node)
        return node
    }

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-group-\(UUID().uuidString)")
    }

    override func tearDown() {
        nodes.forEach { $0.stop() }
        nodes = []
        try? FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testJoinWithPINPairsBothWays() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a1", delegate: da, group: "482915")
        let b = try node("b1", delegate: db)
        let join = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        XCTAssertEqual(join.groupName, "Biuro")
        XCTAssertEqual(join.peer.id, "a1")
        let onA = try XCTUnwrap(a.store.peer("b1"))
        let onB = try XCTUnwrap(b.store.peer("a1"))
        XCTAssertEqual(onA.key, onB.key, "Ten sam klucz parowania po obu stronach")
        XCTAssertEqual(onA.groupIDs, [groupID])
        XCTAssertEqual(onB.viaGroup, true)
        XCTAssertTrue(da.codes.isEmpty && db.codes.isEmpty, "Bez porównywania kodów")
        XCTAssertEqual(da.groupJoins.first?.incoming, true)
        // Zwykłe sparowane połączenie działa od razu.
        try await b.sendClipboard("z grupy", to: onB, host: "127.0.0.1", port: a.port)
        XCTAssertEqual(da.clips, ["z grupy"])
    }

    @MainActor
    func testWrongPINRefusedAndCounted() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a2", delegate: da, group: "482915")
        let b = try node("b2", delegate: db)
        do {
            _ = try await b.joinGroup(groupID, pin: "000000", host: "127.0.0.1", port: a.port)
            XCTFail("Zły PIN nie może przejść")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "pin", message: nil))
        }
        XCTAssertNil(a.store.peer("b2"))
        XCTAssertNil(b.store.peer("a2"))
        XCTAssertEqual(a.groups?.group(groupID)?.failures, 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(da.groupFailures.count, 1)
    }

    @MainActor
    func testLockedAfterTooManyWrongPINs() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a3", delegate: da, group: "482915")
        let b = try node("b3", delegate: db)
        for _ in 0..<(FerryGroup.maxFailures - 1) { a.groups?.noteFailure(groupID) }
        _ = try? await b.joinGroup(groupID, pin: "111111", host: "127.0.0.1", port: a.port)
        XCTAssertEqual(a.groups?.group(groupID)?.locked, true)
        // Zablokowana: nawet dobry PIN nie przechodzi, dopóki użytkownik nie odblokuje.
        do {
            _ = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
            XCTFail("Zablokowana grupa")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "group-locked", message: nil))
        }
        a.groups?.unlock(groupID)
        _ = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        XCTAssertNotNil(a.store.peer("b3"))
    }

    @MainActor
    func testUnknownGroupRefused() async throws {
        let a = try node("a4", delegate: TestDelegate())
        let b = try node("b4", delegate: TestDelegate())
        do {
            _ = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
            XCTFail("Brak grupy")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "no-group", message: nil))
        }
    }

    @MainActor
    func testRejoinKeepsCodePairingAndRefreshesKey() async throws {
        // Już sparowane kodem: dołączenie do grupy dopisuje grupę, ale nie robi z nich „tylko z grupy”.
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a5", delegate: da, group: "482915")
        let b = try node("b5", delegate: db)
        try await b.pair(host: "127.0.0.1", port: a.port)
        _ = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        XCTAssertNil(try XCTUnwrap(b.store.peer("a5")).viaGroup)
        XCTAssertEqual(a.store.peer("b5")?.key, b.store.peer("a5")?.key)
        XCTAssertEqual(a.store.peer("b5")?.groupIDs, [groupID])
    }

    @MainActor
    func testLeaveTellsMember() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a6", delegate: da, group: "482915")
        let b = try node("b6", delegate: db)
        let join = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        try await b.notifyGroupLeave(groupID, to: join.peer, host: "127.0.0.1", port: a.port)
        XCTAssertEqual(da.leftGroups.first?.peer, "b6")
        XCTAssertEqual(da.leftGroups.first?.group, groupID)
    }

    func testAutoJoinRules() {
        let now = Date()
        XCTAssertTrue(FerryModel.shouldAutoJoin(me: "a", them: "b", attempt: nil, now: now))
        XCTAssertFalse(FerryModel.shouldAutoJoin(me: "b", them: "a", attempt: nil, now: now), "Zaczyna tylko mniejsze id")
        XCTAssertFalse(FerryModel.shouldAutoJoin(me: "a", them: "b", attempt: (now.addingTimeInterval(-10), 1), now: now))
        XCTAssertTrue(FerryModel.shouldAutoJoin(me: "a", them: "b", attempt: (now.addingTimeInterval(-61), 1), now: now))
        XCTAssertFalse(FerryModel.shouldAutoJoin(me: "a", them: "b", attempt: (now.addingTimeInterval(-600), FerryModel.groupAttemptLimit),
                                                 now: now), "Po kilku nieudanych — koniec")
    }

    @MainActor
    func testGroupTransferTaggedOnBothSides() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a7", delegate: da, group: "482915")
        let b = try node("b7", delegate: db)
        let join = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        b.groups?.save(FerryGroup(id: groupID, name: "Biuro", pin: "482915"))
        let file = root.appending(path: "raport.txt")
        try Data("dla grupy".utf8).write(to: file)
        try await b.sendFiles([file], to: join.peer, host: "127.0.0.1", port: a.port, group: groupID)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(db.transferGroups, [groupID], "Wysłane w grupie")
        XCTAssertEqual(da.transferGroups, [groupID], "Odebrane w grupie")
        // Zwykła wysyłka — bez grupy.
        try await b.sendFiles([file], to: join.peer, host: "127.0.0.1", port: a.port)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(da.transferGroups.last, .some(nil))
    }

    @MainActor
    func testGroupFolderSyncUsesGroupFolder() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a8", delegate: da, group: "482915")
        let b = try node("b8", delegate: db)
        let join = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        // A: folder grupy i osobny folder pary — runda grupy nie może dotknąć folderu pary.
        let groupA = SyncFolder(root: root.appending(path: "GroupA")), groupB = SyncFolder(root: root.appending(path: "GroupB"))
        let pairA = SyncFolder(root: root.appending(path: "PairA"))
        for folder in [groupA, groupB, pairA] { try FileManager.default.createDirectory(at: folder.root, withIntermediateDirectories: true) }
        try Data("plan".utf8).write(to: groupA.root.appending(path: "plan.txt"))
        da.groupFolders[groupID] = groupA
        da.syncFolder = pairA
        let (base, report) = try await b.syncRound(with: join.peer, host: "127.0.0.1", port: a.port, folder: groupB, base: [:], group: groupID)
        XCTAssertEqual(report.pulled, 1)
        XCTAssertEqual(try String(contentsOf: groupB.root.appending(path: "plan.txt"), encoding: .utf8), "plan")
        XCTAssertEqual(Array(base.keys), ["plan.txt"])
        XCTAssertTrue(pairA.list().isEmpty)
        // Grupa bez wspólnego folderu po drugiej stronie → „disabled”.
        da.groupFolders = [:]
        do {
            _ = try await b.syncRound(with: join.peer, host: "127.0.0.1", port: a.port, folder: groupB, base: base, group: groupID)
            XCTFail("Folder grupy wyłączony")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
        da.groupFolders[groupID] = groupA
        try await b.pokeSync(join.peer, host: "127.0.0.1", port: a.port, group: groupID)
        XCTAssertEqual(da.groupPokes, [groupID])
    }

    @MainActor
    func testStreamMessageReachesMember() async throws {
        let da = TestDelegate(), db = TestDelegate()
        let a = try node("a9", delegate: da, group: "482915")
        let b = try node("b9", delegate: db)
        let join = try await b.joinGroup(groupID, pin: "482915", host: "127.0.0.1", port: a.port)
        try await b.notifyGroupStream(groupID, on: true, to: join.peer, host: "127.0.0.1", port: a.port)
        try await b.notifyGroupStream(groupID, on: false, to: join.peer, host: "127.0.0.1", port: a.port)
        XCTAssertEqual(da.streams.map(\.on), [true, false])
        XCTAssertEqual(da.streams.first?.peer, "b9")
    }

    func testGroupScreenAccess() {
        let none = FerryModel.groupAccess(peerGroups: ["g"], streaming: [], control: [])
        XCTAssertFalse(none.view || none.control)
        let stream = FerryModel.groupAccess(peerGroups: ["g"], streaming: ["g"], control: [])
        XCTAssertTrue(stream.view)
        XCTAssertFalse(stream.control, "Nadawanie to tylko oglądanie")
        let control = FerryModel.groupAccess(peerGroups: ["g"], streaming: [], control: ["g"])
        XCTAssertTrue(control.view && control.control)
        let outsider = FerryModel.groupAccess(peerGroups: ["inna"], streaming: ["g"], control: ["g"])
        XCTAssertFalse(outsider.view || outsider.control, "Spoza grupy — nic")
    }
}

