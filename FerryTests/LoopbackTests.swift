import XCTest
@testable import Ferry

/// Delegat testowy: decyzje parowania i zapis zdarzeń.
@MainActor
final class TestDelegate: FerryNodeDelegate {
    var acceptPairing = true
    var clipboardEnabled = true
    var filesEnabled = true
    /// Odpowiedź na „Pytaj przed przyjęciem plików” (nil = nie pytaj).
    var approveFiles: Bool?
    var approvalRequests = 0
    /// Komputery „rozłączone” — ich połączenia są odrzucane.
    var blocked: Set<String> = []
    /// Odpowiedź na „Pytaj przed zmianą plików w Ferry Sync” (nil = nie pytaj).
    var approveSync: Bool?
    var codes: [String] = []
    var clips: [String] = []
    var paired: [PairedPeer] = []
    var finished: [[URL]] = []
    var failures: [String] = []

    func node(_ node: FerryNode, confirmPairingWith peer: Hello, code: String, incoming: Bool) async -> Bool {
        codes.append(code)
        return acceptPairing
    }

    func node(_ node: FerryNode, pairingEndedWith peerID: String) {}

    func node(_ node: FerryNode, allowsSessionFrom peerID: String) -> Bool { !blocked.contains(peerID) }

    var pausedBy: [String: Bool] = [:]
    var pauseReasons: [String?] = []

    func node(_ node: FerryNode, peer peerID: String, pausedUs: Bool, reason: String?) {
        pausedBy[peerID] = pausedUs
        pauseReasons.append(reason)
    }

    func node(_ node: FerryNode, approveSyncChange path: String, deletion: Bool, from peer: PairedPeer, timeout: TimeInterval) async -> Bool {
        approveSync ?? true
    }

    /// Ile „użytkownik” myśli przed decyzją (test podtrzymywania `wait`).
    var approvalDelay: TimeInterval = 0
    var approvalTimeouts: [TimeInterval] = []

    func node(_ node: FerryNode, approveFiles count: Int, bytes: Int64, from peer: PairedPeer, timeout: TimeInterval) async -> Bool {
        guard let approveFiles else { return true }
        approvalRequests += 1
        approvalTimeouts.append(timeout)
        if approvalDelay > 0 { try? await Task.sleep(for: .seconds(approvalDelay)) }
        return approveFiles
    }

    func node(_ node: FerryNode, didPair peer: PairedPeer) { paired.append(peer) }

    var groupJoins: [(group: String, peer: String, incoming: Bool)] = []
    var groupFailures: [(group: String, locked: Bool)] = []
    func node(_ node: FerryNode, joinedGroup group: String, peer: PairedPeer, incoming: Bool) {
        groupJoins.append((group, peer.id, incoming))
    }
    func node(_ node: FerryNode, groupPINFailed group: String, locked: Bool) { groupFailures.append((group, locked)) }
    var groupFolders: [String: SyncFolder] = [:]
    var groupPokes: [String] = []
    func node(_ node: FerryNode, groupSyncFolder group: String, for peer: PairedPeer) -> SyncFolder? { groupFolders[group] }
    func node(_ node: FerryNode, groupSyncPokedBy peer: PairedPeer, group: String) { groupPokes.append(group) }
    var streams: [(peer: String, group: String, on: Bool)] = []
    func node(_ node: FerryNode, peer peerID: String, groupStream group: String, on: Bool) { streams.append((peerID, group, on)) }
    var leftGroups: [(peer: String, group: String)] = []
    func node(_ node: FerryNode, peer peerID: String, leftGroup group: String) { leftGroups.append((peerID, group)) }

    var images: [Data] = []
    var acceptsClipboardFiles = true
    var clipboardFileURLs: [URL] = []
    func nodeAcceptsClipboardFiles(_ node: FerryNode) -> Bool { clipboardEnabled && acceptsClipboardFiles }
    func node(_ node: FerryNode, clipboardFiles urls: [URL], from peer: PairedPeer) { clipboardFileURLs += urls }
    var richClips: [RichText] = []

    func node(_ node: FerryNode, receivedClipboard content: ClipboardContent, from peer: PairedPeer) -> Bool {
        guard clipboardEnabled else { return false }
        switch content {
        case let .text(text): clips.append(text)
        case let .image(png): images.append(png)
        case let .rich(rich):
            clips.append(rich.text)
            richClips.append(rich)
        }
        return true
    }

    func nodeAcceptsFiles(_ node: FerryNode) -> Bool { filesEnabled }

    var syncFolder: SyncFolder?
    var pokes = 0
    func node(_ node: FerryNode, syncFolderFor peer: PairedPeer) -> SyncFolder? { syncFolder }
    func node(_ node: FerryNode, syncPokedBy peer: PairedPeer) { pokes += 1 }

    var access: RemoteAccess?
    var sessions: [(RemoteKind, Bool)] = []
    func node(_ node: FerryNode, remoteAccessFor peer: PairedPeer) -> RemoteAccess? { access }
    func node(_ node: FerryNode, remoteSession peer: PairedPeer, kind: RemoteKind, active: Bool) { sessions.append((kind, active)) }

    var status: PeerStatus?
    func nodeStatus(_ node: FerryNode) -> PeerStatus? { status }

    var drags: [(String, [URL])] = []
    func node(_ node: FerryNode, dragReceived batch: String, urls: [URL]) { drags.append((batch, urls)) }

    var pull: ClipboardPull = .disabled
    func nodeClipboardForPull(_ node: FerryNode) -> ClipboardPull { pull }

    var transferGroups: [String?] = []
    var updates: [TransferUpdate] = []
    func node(_ node: FerryNode, transfer: TransferUpdate) {
        updates.append(transfer)
        if case .finished = transfer.phase { transferGroups.append(transfer.groupID) }
        switch transfer.phase {
        case let .finished(urls) where transfer.direction == .incoming: finished.append(urls)
        case let .failed(message): failures.append(message)
        default: break
        }
    }
}

final class LoopbackTests: XCTestCase {
    var root: URL!
    var a: FerryNode!
    var b: FerryNode!
    var delegateA: TestDelegate!
    var delegateB: TestDelegate!
    private static var nextPort: UInt16 = 48800

    @MainActor
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-loop-\(UUID().uuidString)")
        a = FerryNode(identity: LocalIdentity(id: "aaaa", name: "Mac A"), store: PeerStore(directory: root.appending(path: "A")),
                     downloads: root.appending(path: "A-dl"))
        b = FerryNode(identity: LocalIdentity(id: "bbbb", name: "PC B", platform: "windows"),
                     store: PeerStore(directory: root.appending(path: "B")), downloads: root.appending(path: "B-dl"))
        delegateA = TestDelegate()
        delegateB = TestDelegate()
        a.delegate = delegateA
        b.delegate = delegateB
        try a.start(preferredPort: Self.nextPort, attempts: 20)
        try b.start(preferredPort: a.port + 1, attempts: 20)
        Self.nextPort = b.port + 1
    }

    override func tearDownWithError() throws {
        a.stop()
        b.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func pairAB() async throws -> PairedPeer {
        try await a.pair(host: "127.0.0.1", port: b.port)
    }

    @MainActor
    func testPairingStoresSameKeyOnBothSides() async throws {
        let peerB = try await pairAB()
        XCTAssertEqual(peerB.id, "bbbb")
        XCTAssertEqual(peerB.platform, "windows")
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        XCTAssertEqual(b.store.peer("aaaa")?.key, peerB.key, "Ten sam klucz po obu stronach")
        XCTAssertEqual(delegateA.codes.count, 1)
        XCTAssertEqual(delegateA.codes, delegateB.codes, "Ten sam kod na obu ekranach")
    }

    /// Uzgadnianie przerwane po zarezerwowaniu parowania (zły klucz) nie blokuje kolejnych parowań.
    func testBrokenPairingHelloDoesNotBlockPairing() async throws {
        var badKey = Data(count: 65)
        badKey[0] = 4 // poprawna długość, ale to nie jest punkt na krzywej
        let hello: [String: Any] = ["t": "hello", "v": 1, "id": "zzzz", "name": "Zły", "platform": "mac", "mode": "pair",
                                    "key": badKey.base64EncodedString(), "nonce": Data(count: 32).base64EncodedString()]
        for _ in 0..<3 {
            let channel = try await FrameChannel.connect(host: "127.0.0.1", port: b.port)
            try await channel.send(JSONSerialization.data(withJSONObject: hello))
            _ = try? await channel.receive()
            channel.close()
        }
        let peer = try await pairAB()
        XCTAssertEqual(peer.id, "bbbb")
    }

    @MainActor
    func testDeclinedPairingStoresNothing() async throws {
        delegateB.acceptPairing = false
        do {
            _ = try await pairAB()
            XCTFail("Parowanie powinno być odrzucone")
        } catch {
            XCTAssertEqual(error as? FerryError, .declined)
        }
        XCTAssertNil(a.store.peer("bbbb"))
        XCTAssertNil(b.store.peer("aaaa"))
    }

    @MainActor
    func testClipboardBothWays() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        try await a.sendClipboard("Zażółć gęślą jaźń 🚀", to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.clips, ["Zażółć gęślą jaźń 🚀"])

        let peerA = try XCTUnwrap(b.store.peer("aaaa"))
        try await b.sendClipboard("z powrotem", to: peerA, host: "127.0.0.1", port: a.port)
        XCTAssertEqual(delegateA.clips, ["z powrotem"])

        delegateB.clipboardEnabled = false
        do {
            try await a.sendClipboard("nie dojdzie", to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Odbiór wyłączony")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    /// Tekst sformatowany (PROTOCOL 7.6): z `clip-rich` po obu stronach — RTF i HTML; bez niego — sam tekst.
    @MainActor
    func testRichClipboardOnlyWithCapability() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let rich = RichText(text: "Pogrubiony", rtf: Data("{\\rtf1 {\\b Pogrubiony}}".utf8), html: "<b>Pogrubiony</b>")
        try await a.sendClipboard(.rich(rich), to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.richClips, [rich])

        // Odbiorca bez `clip-rich` (np. Windows 2.0): zwykły tekst, bez pól formatowania.
        let old = FerryNode(identity: LocalIdentity(id: "cccc", name: "PC stary", platform: "windows",
                                                    caps: Caps.all.subtracting([Caps.clipRich])),
                            store: PeerStore(directory: root.appending(path: "C")), downloads: root.appending(path: "C-dl"))
        let delegateC = TestDelegate()
        old.delegate = delegateC
        try old.start(preferredPort: b.port + 1, attempts: 20)
        defer { old.stop() }
        Self.nextPort = old.port + 1
        let peerC = try await a.pair(host: "127.0.0.1", port: old.port)
        try await waitUntil { old.store.peer("aaaa") != nil }
        try await a.sendClipboard(.rich(rich), to: peerC, host: "127.0.0.1", port: old.port)
        XCTAssertEqual(delegateC.clips, ["Pogrubiony"])
        XCTAssertTrue(delegateC.richClips.isEmpty)
    }

    /// Pliki ze schowka (PROTOCOL 7.7): do folderu tymczasowego i do schowka, nie do Pobranych; bez `clip-files` — odmowa.
    @MainActor
    func testClipboardFiles() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let source = root.appending(path: "kopiowane")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("notatka".utf8).write(to: source.appending(path: "notatka.txt"))
        let batch = "clip-test-\(UUID().uuidString.prefix(8).lowercased())"
        try await a.sendFiles([source.appending(path: "notatka.txt")], to: peerB, host: "127.0.0.1", port: b.port, clipBatch: batch)
        try await waitUntil { !self.delegateB.clipboardFileURLs.isEmpty }
        let received = try XCTUnwrap(delegateB.clipboardFileURLs.first)
        XCTAssertEqual(received.lastPathComponent, "notatka.txt")
        XCTAssertTrue(received.path.hasPrefix(FerryNode.dragRoot.path), "Folder tymczasowy, nie Pobrane")
        XCTAssertTrue(delegateB.finished.isEmpty, "Nie jako zwykły odbiór")
        XCTAssertTrue(delegateA.updates.isEmpty, "Nadawca nie pokazuje tego na liście przesyłania")
        try? FileManager.default.removeItem(at: FerryNode.dragFolder(batch)!)

        delegateB.acceptsClipboardFiles = false
        do {
            try await a.sendFiles([source.appending(path: "notatka.txt")], to: peerB, host: "127.0.0.1", port: b.port, clipBatch: batch)
            XCTFail("Pliki przez schowek wyłączone")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    /// Potok małych plików (PROTOCOL 7.8): wiele plików i jeden duży pomiędzy — wszystko dociera w całości.
    @MainActor
    func testManySmallFilesInPipeline() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let folder = root.appending(path: "male/Zdjęcia")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<120 { try Data("plik \(index)".utf8).write(to: folder.appending(path: "p\(index).txt")) }
        let big = Data((0..<(3 * 1024 * 1024)).map { UInt8($0 % 251) })
        try big.write(to: folder.appending(path: "p50-duzy.bin"))
        try await a.sendFiles([folder], to: peerB, host: "127.0.0.1", port: b.port)
        try await waitUntil { !self.delegateB.finished.isEmpty }
        let received = root.appending(path: "B-dl/Zdjęcia")
        let names = try FileManager.default.contentsOfDirectory(atPath: received.path)
        XCTAssertEqual(names.count, 121)
        XCTAssertEqual(try Data(contentsOf: received.appending(path: "p77.txt")), Data("plik 77".utf8))
        XCTAssertEqual(try Data(contentsOf: received.appending(path: "p50-duzy.bin")), big)
    }

    @MainActor
    func testFilesAndFoldersWithNameConflicts() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let source = root.appending(path: "src")
        let folder = source.appending(path: "Projekt")
        try FileManager.default.createDirectory(at: folder.appending(path: "pod"), withIntermediateDirectories: true)
        let big = Data((0..<(700 * 1024)).map { UInt8($0 % 251) }) // > 2 kawałki po 256 KiB
        try big.write(to: source.appending(path: "duży.bin"))
        try Data("a".utf8).write(to: folder.appending(path: "a.txt"))
        try Data("b".utf8).write(to: folder.appending(path: "pod/b.txt"))
        try Data().write(to: folder.appending(path: "pusty.txt"))

        try await a.sendFiles([source.appending(path: "duży.bin"), folder], to: peerB, host: "127.0.0.1", port: b.port)
        let dl = root.appending(path: "B-dl")
        XCTAssertEqual(try Data(contentsOf: dl.appending(path: "duży.bin")), big)
        XCTAssertEqual(try String(contentsOf: dl.appending(path: "Projekt/pod/b.txt"), encoding: .utf8), "b")
        XCTAssertEqual(try Data(contentsOf: dl.appending(path: "Projekt/pusty.txt")).count, 0)
        try await waitUntil { !self.delegateB.finished.isEmpty }
        XCTAssertEqual(delegateB.finished.last?.map(\.lastPathComponent), ["duży.bin", "Projekt"])

        // Drugi raz: nic nie nadpisujemy, folder trafia w całości do „Projekt (1)”.
        try await a.sendFiles([source.appending(path: "duży.bin"), folder], to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl.appending(path: "duży (1).bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl.appending(path: "Projekt (1)/pod/b.txt").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dl.path).filter { $0.hasSuffix(".part") }
        XCTAssertEqual(leftovers, [], "Bez plików tymczasowych")
    }

    @MainActor
    func testFilesRefusedWhenDisabled() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        delegateB.filesEnabled = false
        let file = root.appending(path: "x.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        do {
            try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Odbiór plików wyłączony")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    @MainActor
    func testFilesNeedApproval() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let file = root.appending(path: "do-akceptacji.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        delegateB.approveFiles = false
        do {
            try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Odbiorca odrzucił")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "declined", message: nil))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.downloads.appending(path: "do-akceptacji.txt").path))
        delegateB.approveFiles = true
        try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
        try await waitUntil { FileManager.default.fileExists(atPath: self.b.downloads.appending(path: "do-akceptacji.txt").path) }
        XCTAssertEqual(delegateB.approvalRequests, 2)
    }

    @MainActor
    func testApprovalKeptAliveWithWait() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        let file = root.appending(path: "dlugo.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        // Nadawca czeka na odpowiedź 1 s, „użytkownik” myśli 2 s — przechodzi tylko dzięki `wait` co 0,3 s.
        let (reply, interval) = (FerryNode.replyTimeout, FerryNode.waitInterval)
        FerryNode.replyTimeout = 1
        FerryNode.waitInterval = 0.3
        defer {
            FerryNode.replyTimeout = reply
            FerryNode.waitInterval = interval
        }
        delegateB.approveFiles = true
        delegateB.approvalDelay = 2
        try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
        try await waitUntil { FileManager.default.fileExists(atPath: self.b.downloads.appending(path: "dlugo.txt").path) }
        XCTAssertEqual(delegateB.approvalTimeouts, [FerryNode.longApprovalTimeout], "Mac ↔ Mac: 2 minuty na decyzję")
    }

    @MainActor
    func testDisconnectedDeviceIsRefusedButStaysPaired() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        delegateB.blocked = ["aaaa"]
        do {
            try await a.sendClipboard("rozłączony", to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("B jest rozłączony z A")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "paused", message: nil))
        }
        XCTAssertNotNil(b.store.peer("aaaa"), "Rozłączenie nie zapomina urządzenia")
        XCTAssertFalse(delegateB.clips.contains("rozłączony"))
        delegateB.blocked = []
        try await a.sendClipboard("znowu połączony", to: peerB, host: "127.0.0.1", port: b.port)
        try await waitUntil { self.delegateB.clips.contains("znowu połączony") }
        // Druga strona dowiaduje się od razu o rozłączeniu i ponownym połączeniu.
        try await a.notifyPause(true, to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.pausedBy["aaaa"], true)
        try await a.notifyPause(false, to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.pausedBy["aaaa"], false)
        // Powód („quit” przy zamykaniu, „auto” przy starcie) dociera do drugiej strony.
        delegateB.pauseReasons = []
        try await a.notifyPause(true, to: peerB, host: "127.0.0.1", port: b.port, reason: "quit")
        try await a.notifyPause(false, to: peerB, host: "127.0.0.1", port: b.port, reason: "auto")
        XCTAssertEqual(delegateB.pauseReasons, ["quit", "auto"])
        // „Połącz” musi dotrzeć także wtedy, gdy druga strona jest rozłączona (odrzuca wszystko inne).
        delegateB.blocked = ["aaaa"]
        try await a.notifyPause(true, to: peerB, host: "127.0.0.1", port: b.port)
        try await a.notifyPause(false, to: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(delegateB.pausedBy["aaaa"], false)
    }

    func testSessionDecisionHealsOneSidedDisconnect() {
        // Połączony — wpuszczamy.
        XCTAssertEqual(FerryModel.sessionDecision(disconnected: false, pausedByPeer: false, autoConnectOff: false), .allow)
        // Sam się rozłączyłem — odrzucam, dopóki nie kliknę „Połącz”.
        XCTAssertEqual(FerryModel.sessionDecision(disconnected: true, pausedByPeer: false, autoConnectOff: false), .refuse)
        // Rozłączony tylko przez drugą stronę, a ona znowu się odzywa — połączyła się z powrotem, łączymy się też.
        XCTAssertEqual(FerryModel.sessionDecision(disconnected: true, pausedByPeer: true, autoConnectOff: false), .reconnect)
        // „Łącz automatycznie” wyłączone — czeka na moje „Połącz”.
        XCTAssertEqual(FerryModel.sessionDecision(disconnected: true, pausedByPeer: true, autoConnectOff: true), .refuse)
    }

    func testResumeRespectsAutoConnect() {
        XCTAssertTrue(FerryModel.resumeConnects(reason: nil, autoConnectOff: true), "„Połącz” po drugiej stronie łączy zawsze")
        XCTAssertTrue(FerryModel.resumeConnects(reason: "auto", autoConnectOff: false), "Start z łączeniem automatycznym po obu stronach")
        XCTAssertFalse(FerryModel.resumeConnects(reason: "auto", autoConnectOff: true), "Tu łączenie automatyczne wyłączone — czeka na „Połącz”")
    }

    @MainActor
    func testLocalWriteFailureIsExplainedOnReceiver() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        // Folder Pobrane/Ferry nie do zapisu (w jego miejscu plik) — jak brak zgody macOS na Pobrane.
        try FileManager.default.createDirectory(at: b.downloads.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: b.downloads)
        try Data("x".utf8).write(to: b.downloads)
        let file = root.appending(path: "do-zapisu.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        do {
            try await a.sendFiles([file], to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Zapis po stronie B niemożliwy")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "io", message: nil), "Nadawca: drugi komputer nie mógł zapisać (to nie sieć)")
        }
        try await waitUntil { self.delegateB.failures.contains(FerryNode.localWriteFailure) }
    }

    @MainActor
    func testForgottenDeviceReportsUnknown() async throws {
        let peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        b.store.remove("aaaa")
        do {
            try await a.sendClipboard("x", to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("B zapomniał A")
        } catch {
            XCTAssertEqual(error as? FerryError, .unknownDevice)
        }
    }

    @MainActor
    func testWrongKeyIsRejected() async throws {
        var peerB = try await pairAB()
        try await waitUntil { self.b.store.peer("aaaa") != nil }
        peerB.key = Data(repeating: 7, count: 32)
        do {
            try await a.sendClipboard("x", to: peerB, host: "127.0.0.1", port: b.port)
            XCTFail("Zły klucz")
        } catch {
            XCTAssertEqual(error as? FerryError, .unknownDevice)
        }
        XCTAssertEqual(delegateB.clips, [])
    }

    func testUnreachableHost() async {
        do {
            let peer = PairedPeer(id: "x", name: "x", platform: "mac", key: Data(count: 32))
            try await a.sendClipboard("x", to: peer, host: "127.0.0.1", port: 9)
            XCTFail("Nikt nie nasłuchuje")
        } catch {
            XCTAssertEqual(error as? FerryError, .unreachable)
        }
    }

    func waitUntil(_ condition: @escaping () -> Bool, timeout: TimeInterval = 3) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { XCTFail("Nie doczekano się"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
