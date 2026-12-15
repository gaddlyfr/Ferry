import XCTest
@testable import Ferry

/// Testowe źródło klatek: numer klatki w treści.
final class FakeSource: ScreenSource, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0

    private(set) var lastSettings: ScreenSettings?
    private(set) var keyRequests = 0
    var h264Enabled = true
    private let encoder = H264Encoder()

    var supportsH264: Bool { h264Enabled }
    var fakeDisplays: [DisplayInfo] = [DisplayInfo(id: 0, name: "Główny", width: 1920, height: 1080, main: true),
                                       DisplayInfo(id: 1, name: "Boczny", width: 1080, height: 1920, main: false)]
    var displays: [DisplayInfo] { fakeDisplays }

    func requestKeyframe() {
        lock.lock()
        keyRequests += 1
        lock.unlock()
        encoder.requestKeyframe()
    }

    func capture(_ settings: ScreenSettings, codec: ScreenCodec) async throws -> ScreenFrame {
        lock.lock()
        lastSettings = settings
        count += codec == .h264 ? 1 : 0
        let n = count
        lock.unlock()
        if codec == .h264 {
            // Prawdziwe H.264 z ruchomego wzoru 320×180.
            guard let (data, isKey) = encoder.encode(H264Tests.frame(n, width: 320, height: 180), fps: settings.fps, quality: settings.quality) else {
                throw FerryError.remote(code: "io", message: nil)
            }
            return ScreenFrame(jpeg: data, width: 320, height: 180, codec: .h264, isKey: isKey)
        }
        return try await captureJPEG(settings)
    }

    private func captureJPEG(_ settings: ScreenSettings) async throws -> ScreenFrame {
        let maxWidth = settings.maxWidth
        lock.lock()
        count += 1
        let n = count
        lock.unlock()
        return ScreenFrame(jpeg: Data("klatka \(n)".utf8), width: min(maxWidth, 800), height: 500)
    }
}

/// Testowy wykonawca: zapisuje zdarzenia; kursor „wyjeżdża”, gdy suma ruchów w lewo przekroczy 100.
final class FakeSink: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [InputEvent] = []
    private(set) var shared: (edge: ScreenEdge, position: Double)?
    private var x = 0.0
    private var onLeave: (@Sendable (Double) -> Void)?
    private(set) var ended = false
    private(set) var releasedAll = 0

    func releaseAll() {
        lock.lock()
        releasedAll += 1
        lock.unlock()
    }

    func apply(_ event: InputEvent, from peer: PairedPeer) {
        lock.lock()
        events.append(event)
        var leave: (@Sendable (Double) -> Void)?
        if case let .relative(dx, _) = event {
            x += dx
            if x < -100 { leave = onLeave; onLeave = nil }
        }
        lock.unlock()
        leave?(0.25)
    }

    private(set) var sharedDisplay: Int?
    func beginShared(edge: ScreenEdge, position: Double, display: Int?, from peer: PairedPeer, onLeave: @escaping @Sendable (Double) -> Void) {
        lock.lock()
        shared = (edge, position)
        sharedDisplay = display
        self.onLeave = onLeave
        lock.unlock()
    }

    func endShared() {
        lock.lock()
        ended = true
        lock.unlock()
    }

    private(set) var drags: [(batch: String, names: [String])] = []
    func drag(batch: String, names: [String]) {
        lock.lock()
        drags.append((batch, names))
        lock.unlock()
    }
}

final class RemoteTests: XCTestCase {
    private var root: URL!
    private var a: FerryNode!
    private var b: FerryNode!
    private var delegateA: TestDelegate!
    private var delegateB: TestDelegate!
    private let source = FakeSource()
    private let sink = FakeSink()
    private static var nextPort: UInt16 = 53800

    @MainActor
    private func makeNodes(view: Bool = true, control: Bool = true) async throws -> PairedPeer {
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-remote-\(UUID().uuidString)")
        a = FerryNode(identity: LocalIdentity(id: "aaaa", name: "Mac"), store: PeerStore(directory: root.appending(path: "A")),
                      downloads: root.appending(path: "A-dl"))
        b = FerryNode(identity: LocalIdentity(id: "bbbb", name: "PC", platform: "windows"),
                      store: PeerStore(directory: root.appending(path: "B")), downloads: root.appending(path: "B-dl"))
        delegateA = TestDelegate()
        delegateB = TestDelegate()
        delegateB.access = RemoteAccess(view: view, control: control, source: source, sink: sink)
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

    @MainActor
    func testViewAndControl() async throws {
        let peerB = try await makeNodes()
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, settings: ScreenSettings(maxWidth: 640, fps: 30, quality: 0.5), codec: .jpeg, control: true)
        XCTAssertTrue(screen.control)
        XCTAssertEqual(screen.width, 640)
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { frame in await frames.add(frame) } }
        await screen.send(.move(x: 0.5, y: 0.25))
        await screen.send(.button(0, down: true))
        await screen.send(.key(code: "KeyA", down: true))
        for _ in 0..<150 where await frames.count < 3 || sink.events.count < 3 { try await Task.sleep(nanoseconds: 20_000_000) }
        let received = await frames.frames
        XCTAssertGreaterThanOrEqual(received.count, 3)
        XCTAssertTrue(String(decoding: received[0].jpeg, as: UTF8.self).hasPrefix("klatka "), "Wysyłana jest najnowsza klatka")
        XCTAssertEqual(sink.events, [.move(x: 0.5, y: 0.25), .button(0, down: true), .key(code: "KeyA", down: true)])
        XCTAssertEqual(delegateB.sessions.first.map { $0.0 == .screen && $0.1 }, true)
        screen.close()
        receiving.cancel()
        for _ in 0..<100 where delegateB.sessions.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(delegateB.sessions.last.map { $0.1 }, false, "Wskaźnik gaśnie po zamknięciu")
        XCTAssertEqual(sink.releasedAll, 1, "Koniec sterowania puszcza wciśnięte klawisze i przyciski")
    }

    @MainActor
    func testDisconnectCutsRunningScreenSession() async throws {
        let peerB = try await makeNodes()
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, settings: ScreenSettings(maxWidth: 640, fps: 30, quality: 0.5),
                                            codec: .jpeg, control: true)
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { frame in await frames.add(frame) } }
        for _ in 0..<100 where await frames.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        // Rozłączenie po stronie B: trwający podgląd od A kończy się od razu.
        b.dropSessions(of: "aaaa")
        let ended = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await receiving.value) == nil }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(ended, "Podgląd przerwany po rozłączeniu")
        screen.close()
    }

    @MainActor
    func testSettingsFpsAndLiveConfig() async throws {
        let peerB = try await makeNodes()
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port,
                                            settings: ScreenSettings(maxWidth: 1280, fps: 30, quality: 0.8), codec: .jpeg, control: false)
        XCTAssertTrue(screen.canConfigure)
        XCTAssertEqual(source.lastSettings, ScreenSettings(maxWidth: 1280, fps: 30, quality: 0.8))
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { await frames.add($0) } }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let perSecond = await frames.count
        XCTAssertGreaterThan(perSecond, 20, "30 kl./s zamiast dawnych 15")
        await screen.configure(ScreenSettings(maxWidth: 640, fps: 5, quality: 0.3))
        for _ in 0..<100 where source.lastSettings?.maxWidth != 640 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(source.lastSettings, ScreenSettings(maxWidth: 640, fps: 5, quality: 0.3))
        let before = await frames.count
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let slow = await frames.count - before
        XCTAssertLessThanOrEqual(slow, 7, "Po zmianie na 5 kl./s")
        screen.close()
        receiving.cancel()
    }

    @MainActor
    func testDisplayChoiceAndSwitchBackToMain() async throws {
        let peerB = try await makeNodes()
        let list = try await a.displays(of: peerB, host: "127.0.0.1", port: b.port)
        XCTAssertEqual(list, source.fakeDisplays)
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port,
                                            settings: ScreenSettings(maxWidth: 1280, fps: 30, quality: 0.8, display: 1), codec: .jpeg, control: false)
        XCTAssertEqual(screen.displays.count, 2)
        XCTAssertEqual(screen.display, 1)
        XCTAssertEqual(source.lastSettings?.display, 1)
        let receiving = Task { try await screen.receiveFrames { _ in } }
        // Powrót na ekran 0 — pole musi dojść, inaczej zostaje poprzedni ekran.
        await screen.configure(ScreenSettings(maxWidth: 1280, fps: 30, quality: 0.8, display: 0))
        for _ in 0..<100 where source.lastSettings?.display != 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(source.lastSettings?.display, 0)
        screen.close()
        receiving.cancel()

        // Zapamiętany ekran zniknął → główny.
        let gone = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port,
                                          settings: ScreenSettings(display: 5), codec: .jpeg, control: false)
        XCTAssertEqual(gone.display, 0)
        gone.close()
        let decoded = try JSONDecoder().decode(ScreenSettings.self, from: Data(#"{"maxWidth":1280,"fps":15,"quality":0.5}"#.utf8))
        XCTAssertEqual(decoded, ScreenSettings(maxWidth: 1280, fps: 15, quality: 0.5, display: 0), "Ustawienia sprzed 1.4")
    }

    func testMacDisplaysStartWithMain() {
        let list = MacDisplays.list()
        XCTAssertFalse(list.isEmpty)
        XCTAssertEqual(list.first?.info.id, 0)
        XCTAssertEqual(list.first?.info.main, true)
        XCTAssertEqual(list.first?.displayID, CGMainDisplayID())
    }

    func testSettingsClampAndLegacyDefaults() {
        XCTAssertEqual(ScreenSettings(json: ["maxWidth": 99999, "fps": 500, "quality": 2], base: .legacy),
                       ScreenSettings(maxWidth: 3840, fps: 60, quality: 0.95))
        XCTAssertEqual(ScreenSettings(json: ["maxWidth": 800], base: .legacy), ScreenSettings(maxWidth: 800, fps: 15, quality: 0.6),
                       "Starsza wersja bez fps i jakości — jak dawniej")
    }

    @MainActor
    func testH264SessionDecodesEveryFrame() async throws {
        let peerB = try await makeNodes()
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, settings: ScreenSettings(maxWidth: 640, fps: 30, quality: 0.6),
                                            codec: .h264, control: false)
        XCTAssertEqual(screen.codec, .h264)
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { await frames.add($0) } }
        for _ in 0..<200 where await frames.count < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        let received = await frames.frames
        XCTAssertGreaterThanOrEqual(received.count, 20)
        XCTAssertTrue(received[0].isKey, "Pierwsza klatka kluczowa")
        let decoder = H264Decoder()
        for (index, frame) in received.enumerated() {
            XCTAssertEqual(frame.codec, .h264)
            XCTAssertNotNil(decoder.decode(frame.jpeg), "Klatka \(index) się dekoduje — żadna nie zginęła po drodze")
        }
        let before = source.keyRequests
        await screen.requestKeyframe()
        for _ in 0..<100 where source.keyRequests == before { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertGreaterThan(source.keyRequests, before, "Prośba o klatkę kluczową dociera")
        screen.close()
        receiving.cancel()
    }

    @MainActor
    func testH264FallsBackToJPEG() async throws {
        let peerB = try await makeNodes()
        source.h264Enabled = false
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, codec: .h264, control: false)
        XCTAssertEqual(screen.codec, .jpeg, "Źródło bez H.264 — JPEG jak dawniej")
        screen.close()
    }

    @MainActor
    func testViewOnlyIgnoresInput() async throws {
        let peerB = try await makeNodes(view: true, control: false)
        let screen = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, codec: .jpeg, control: true)
        XCTAssertFalse(screen.control, "Sterowanie niedozwolone — tylko podgląd")
        try? await screen.channel.send(InputEvent.key(code: "KeyQ", down: true).json) // nawet wysłane ręcznie
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sink.events, [])
        screen.close()
    }

    @MainActor
    func testViewDisabled() async throws {
        let peerB = try await makeNodes(view: false, control: false)
        do {
            _ = try await a.openScreen(of: peerB, host: "127.0.0.1", port: b.port, control: false)
            XCTFail("Podgląd wyłączony")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    @MainActor
    func testSharedMouseEnterAndLeave() async throws {
        let peerB = try await makeNodes()
        let shared = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .left, position: 0.4)
        for _ in 0..<100 where sink.shared == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sink.shared?.edge, .left)
        XCTAssertEqual(sink.shared?.position ?? 0, 0.4, accuracy: 0.001)
        let leave = Task { await shared.waitForLeave() }
        try await shared.send(.relative(dx: 30, dy: 0))
        try await shared.send(.key(code: "ShiftLeft", down: true))
        try await shared.send(.relative(dx: -200, dy: 5)) // wyjazd z powrotem przez lewą krawędź
        let position = await leave.value
        XCTAssertEqual(position ?? 0, 0.25, accuracy: 0.001)
        shared.close()
        for _ in 0..<100 where !sink.ended { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(sink.ended, "Koniec sesji puszcza klawisze i przyciski")
    }

    /// Podtrzymanie (PROTOCOL 6.5): ping nie trafia do wykonawcy i nie kończy sesji.
    @MainActor
    func testSharedKeepAliveIsIgnoredBySink() async throws {
        let peerB = try await makeNodes()
        let shared = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .left, position: 0.5)
        for _ in 0..<100 where sink.shared == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        try await shared.keepAlive()
        try await shared.send(.relative(dx: 5, dy: 0))
        for _ in 0..<100 where sink.events.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sink.events, [.relative(dx: 5, dy: 0)], "Ping pominięty, sesja trwa dalej")
        XCTAssertFalse(sink.ended)
        XCTAssertNil(InputEvent(json: ["t": "input", "k": "ping"]))
        shared.close()
    }

    /// Numer ekranu z układu trafia do strony sterowanej (PROTOCOL 6.5, 1.8.7); bez niego — nil (starsze wersje).
    @MainActor
    func testSharedMouseCarriesDisplay() async throws {
        let peerB = try await makeNodes()
        let shared = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .right, position: 0.5, display: 1)
        for _ in 0..<100 where sink.shared == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sink.shared?.edge, .right)
        XCTAssertEqual(sink.sharedDisplay, 1)
        shared.close()
    }

    @MainActor
    func testDragFilesThroughEdge() async throws {
        let peerB = try await makeNodes()
        let shared = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .left, position: 0.5)
        XCTAssertTrue(shared.canDrag)
        let batch = "abc-123"
        let folder = root.appending(path: "przeciągane")
        try FileManager.default.createDirectory(at: folder.appending(path: "Folder"), withIntermediateDirectories: true)
        try Data("zdjęcie".utf8).write(to: folder.appending(path: "zdjecie.png"))
        try Data("x".utf8).write(to: folder.appending(path: "Folder/x.txt"))
        try await shared.sendDrag(batch: batch, names: ["zdjecie.png", "Folder"])
        for _ in 0..<100 where sink.drags.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sink.drags.first?.batch, batch)
        XCTAssertEqual(sink.drags.first?.names, ["zdjecie.png", "Folder"])

        try await a.sendFiles([folder.appending(path: "zdjecie.png"), folder.appending(path: "Folder")], to: peerB, host: "127.0.0.1",
                              port: b.port, dragBatch: batch)
        for _ in 0..<100 where delegateB.drags.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        let dropped = try XCTUnwrap(delegateB.drags.first)
        XCTAssertEqual(dropped.0, batch)
        XCTAssertEqual(dropped.1.map(\.lastPathComponent), ["zdjecie.png", "Folder"])
        XCTAssertTrue(dropped.1.allSatisfy { $0.path.hasPrefix(FerryNode.dragRoot.path) }, "Folder tymczasowy, nie Pobrane")
        XCTAssertTrue(delegateB.finished.isEmpty, "Nie jako zwykły odbiór")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "B-dl/zdjecie.png").path))
        try? FileManager.default.removeItem(at: FerryNode.dragFolder(batch)!)
        shared.close()

        // Niebezpieczne id paczki → zwykły odbiór do Pobranych.
        XCTAssertNil(FerryNode.dragFolder("../x"))
        XCTAssertNil(FerryNode.dragFolder(""))
        XCTAssertNil(FerryNode.dragFolder(String(repeating: "a", count: 65)))
    }

    @MainActor
    func testSharedDisabledWithoutControl() async throws {
        let peerB = try await makeNodes(view: true, control: false)
        do {
            _ = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .left, position: 0.5)
            XCTFail("Sterowanie wyłączone")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "disabled", message: nil))
        }
    }

    @MainActor
    func testSharedRefusedWhileServerControlsUs() async throws {
        let peerB = try await makeNodes()
        delegateB.access?.sharedBusy = true
        do {
            _ = try await a.openShared(with: peerB, host: "127.0.0.1", port: b.port, edge: .left, position: 0.5)
            XCTFail("Druga strona sama steruje")
        } catch {
            XCTAssertEqual(error as? FerryError, .remote(code: "kvm-busy", message: nil))
        }
        XCTAssertNil(sink.shared)
    }

    func testInputEventJSONRoundTrip() {
        let events: [InputEvent] = [.move(x: 0.1, y: 0.9), .relative(dx: -3, dy: 4), .button(2, down: false), .button(4, down: true), .scroll(dx: 0, dy: -3),
                                    .key(code: "Digit7", down: true)]
        for event in events {
            let json = try! JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: event.json)) as! [String: Any]
            XCTAssertEqual(InputEvent(json: json), event)
        }
        XCTAssertEqual(InputEvent(json: ["k": "move", "x": 7, "y": -1]), .move(x: 1, y: 0), "Współrzędne przycięte do 0…1")
        XCTAssertNil(InputEvent(json: ["k": "button", "b": 9, "down": true]))
    }

    func testKeyMapCoversVectorCodes() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "testvectors/v1.json")
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let codes = try XCTUnwrap(vectors["keyCodes"] as? [String])
        XCTAssertEqual(Set(codes).subtracting(KeyMap.macByCode.keys), [], "Brak w tabeli Maca")
        for code in codes { XCTAssertEqual(KeyMap.codeByMac[KeyMap.macByCode[code]!], code) }
        // Dodatkowe klawisze (2.3): w obie strony jednoznacznie; Print Screen tylko przychodzący (= F13).
        for code in KeyMap.macByCode.keys { XCTAssertEqual(KeyMap.codeByMac[KeyMap.macByCode[code]!], code, code) }
        XCTAssertEqual(KeyMap.macKey(for: "PrintScreen"), KeyMap.macByCode["F13"])
        XCTAssertEqual(KeyMap.codeByMac[KeyMap.macByCode["F13"]!], "F13")
        XCTAssertNil(KeyMap.macKey(for: "AudioVolumeUp"), "Multimedialne osobno (NX_SYSDEFINED)")
        XCTAssertEqual(KeyMap.codeByMedia[KeyMap.mediaByCode["MediaPlayPause"]!], "MediaPlayPause")
        XCTAssertEqual(KeyMap.swapped("ControlLeft"), "MetaLeft")
        XCTAssertEqual(KeyMap.swapped("KeyC"), "KeyC")
    }
}

actor FrameCounter {
    private(set) var frames: [ScreenFrame] = []
    var count: Int { frames.count }
    func add(_ frame: ScreenFrame) { frames.append(frame) }
}
