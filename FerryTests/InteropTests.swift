import CoreVideo
import XCTest
@testable import Ferry

/// Zgodność z wersją dla Windows: prawdziwy ferry-cli (Ferry.Core w C#) przez localhost.
/// Uruchamiane tylko, gdy podano ścieżki (scripts/interop.sh):
///   TEST_RUNNER_FERRY_CLI=<…/ferry-cli.dll> TEST_RUNNER_DOTNET=<…/dotnet> xcodebuild … test
final class InteropTests: XCTestCase {
    private var root: URL!
    private var node: FerryNode!
    private var delegate: TestDelegate!
    private var processes: [Process] = []

    private var cli: String? { ProcessInfo.processInfo.environment["FERRY_CLI"] }
    private var dotnet: String { ProcessInfo.processInfo.environment["DOTNET"] ?? "/usr/local/share/dotnet/dotnet" }

    @MainActor
    override func setUpWithError() throws {
        try XCTSkipIf(cli == nil, "Brak FERRY_CLI — test zgodności pominięty")
        root = FileManager.default.temporaryDirectory.appending(path: "ferry-interop-\(UUID().uuidString)")
        node = FerryNode(identity: LocalIdentity(id: "mac-test", name: "Mac (test)"), store: PeerStore(directory: root.appending(path: "mac")),
                        downloads: root.appending(path: "mac-dl"))
        delegate = TestDelegate()
        node.delegate = delegate
        try node.start(preferredPort: 49500, attempts: 50)
    }

    override func tearDownWithError() throws {
        for process in processes where process.isRunning { process.terminate() }
        node?.stop()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// Uruchamia ferry-cli poza wątkiem głównym (węzeł Maca potrzebuje go do potwierdzeń) i zwraca wyjście.
    private func run(_ arguments: [String], data: String) async throws -> String {
        let (cli, dotnet, root) = (cli!, dotnet, root!)
        return try await Task.detached { try Self.runBlocking(cli: cli, dotnet: dotnet, root: root, arguments, data: data) }.value
    }

    private static func runBlocking(cli: String, dotnet: String, root: URL, _ arguments: [String], data: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli, "--data", root.appending(path: data).path, "--name", "PC (test)", "--yes"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }

    /// `serve` w tle; zwraca port i bufor z wyjściem.
    private func serve(data: String, port: Int) throws -> (UInt16, OutputBuffer) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli!, "--data", root.appending(path: data).path, "--name", "PC (serwer)", "--yes", "serve", "\(port)", "--no-discovery"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let buffer = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in buffer.append(handle.availableData) }
        try process.run()
        processes.append(process)
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            if let line = buffer.text.split(separator: "\n").first(where: { $0.hasPrefix("READY ") }) {
                return (UInt16(line.split(separator: " ")[1])!, buffer)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("ferry-cli serve nie wystartował: \(buffer.text)")
        throw FerryError.timeout
    }

    private func waitFor(_ buffer: OutputBuffer, _ text: String) async throws {
        let end = Date().addingTimeInterval(10)
        while !buffer.text.contains(text) {
            if Date() > end { XCTFail("Brak „\(text)” w: \(buffer.text)"); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    func testWindowsPairsWithMacAndBothWaysTransfer() async throws {
        // 1. Windows (klient) paruje z Makiem (serwer).
        let pairOutput = try await run(["pair", "127.0.0.1", "\(node.port)"], data: "win")
        XCTAssertTrue(pairOutput.contains("PAIRED mac-test Mac (test) mac"), pairOutput)
        let codeLine = pairOutput.split(separator: "\n").first { $0.hasPrefix("CODE ") }
        XCTAssertEqual(codeLine.map { String($0.split(separator: " ")[1]) }, delegate.codes.first, "Ten sam kod po obu stronach")
        let winID = try XCTUnwrap(node.store.all.first { $0.platform == "windows" }?.id)

        // 2. Windows → Mac: schowek i pliki.
        let clip = try await run(["clip", "127.0.0.1", "\(node.port)", "mac-test", "Zażółć gęślą jaźń 🚀 z Windowsa"], data: "win")
        XCTAssertTrue(clip.contains("CLIP OK"), clip)
        XCTAssertEqual(delegate.clips, ["Zażółć gęślą jaźń 🚀 z Windowsa"])

        let src = root.appending(path: "win-src")
        try FileManager.default.createDirectory(at: src.appending(path: "Folder/pod"), withIntermediateDirectories: true)
        let big = Data((0..<(600 * 1024)).map { UInt8(($0 * 7) % 256) })
        try big.write(to: src.appending(path: "zdjęcie.bin"))
        try Data("b".utf8).write(to: src.appending(path: "Folder/pod/b.txt"))
        let send = try await run(["send", "127.0.0.1", "\(node.port)", "mac-test", src.appending(path: "zdjęcie.bin").path,
                            src.appending(path: "Folder").path], data: "win")
        XCTAssertTrue(send.contains("SEND OK"), send)
        let macDL = root.appending(path: "mac-dl")
        XCTAssertEqual(try Data(contentsOf: macDL.appending(path: "zdjęcie.bin")), big)
        XCTAssertEqual(try String(contentsOf: macDL.appending(path: "Folder/pod/b.txt"), encoding: .utf8), "b")

        // 3. Mac → Windows: Windows nasłuchuje z tymi samymi danymi (klucz z parowania).
        let (winPort, output) = try serve(data: "win", port: 49600)
        let winPeer = try XCTUnwrap(node.store.peer(winID))
        try await node.sendClipboard("Pozdrowienia z Maca ✅", to: winPeer, host: "127.0.0.1", port: winPort)
        try await waitFor(output, #"CLIP Mac (test) "Pozdrowienia z Maca "#)

        let macFile = root.appending(path: "raport.pdf")
        try Data(repeating: 42, count: 300 * 1024).write(to: macFile)
        try await node.sendFiles([macFile, src.appending(path: "Folder")], to: winPeer, host: "127.0.0.1", port: winPort)
        try await waitFor(output, "TRANSFER IN Finished")
        let winDL = root.appending(path: "win/dl")
        XCTAssertEqual(try Data(contentsOf: winDL.appending(path: "raport.pdf")).count, 300 * 1024)
        XCTAssertEqual(try String(contentsOf: winDL.appending(path: "Folder/pod/b.txt"), encoding: .utf8), "b")
    }

    @MainActor
    func testSyncBothWaysAndImageAndResume() async throws {
        Trash.move = { try? FileManager.default.removeItem(at: $0) }
        FerryNode.retryDelays = [0.2, 0.2, 0.2]
        let winSync = root.appending(path: "win-sync")
        let macSync = SyncFolder(root: root.appending(path: "mac-sync"))
        try FileManager.default.createDirectory(at: winSync.appending(path: "Dok"), withIntermediateDirectories: true)
        try Data("z Windowsa".utf8).write(to: winSync.appending(path: "Dok/win.txt"))
        try FileManager.default.createDirectory(at: macSync.root, withIntermediateDirectories: true)
        try Data("z Maca".utf8).write(to: macSync.root.appending(path: "mac.txt"))
        delegate.syncFolder = macSync

        // Windows nasłuchuje z folderem synchronizowanym; Mac paruje i prowadzi rundę.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli!, "--data", root.appending(path: "win3").path, "--name", "PC (sync)", "--yes", "--sync", winSync.path,
                             "serve", "49800", "--no-discovery"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let output = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { output.append($0.availableData) }
        try process.run()
        processes.append(process)
        try await waitFor(output, "READY ")
        let winPort = UInt16(output.text.split(separator: "\n").first { $0.hasPrefix("READY ") }!.split(separator: " ")[1])!
        let winPeer = try await node.pair(host: "127.0.0.1", port: winPort)

        var (base, _) = try await node.syncRound(with: winPeer, host: "127.0.0.1", port: winPort, folder: macSync, base: [:])
        XCTAssertEqual(try String(contentsOf: macSync.root.appending(path: "Dok/win.txt"), encoding: .utf8), "z Windowsa")
        XCTAssertEqual(try String(contentsOf: winSync.appending(path: "mac.txt"), encoding: .utf8), "z Maca")
        XCTAssertEqual(base.count, 2)

        // Usunięcie po stronie Windows dociera na Maca.
        try FileManager.default.removeItem(at: winSync.appending(path: "Dok/win.txt"))
        (base, _) = try await node.syncRound(with: winPeer, host: "127.0.0.1", port: winPort, folder: macSync, base: base)
        XCTAssertFalse(FileManager.default.fileExists(atPath: macSync.root.appending(path: "Dok/win.txt").path))

        // Obrazek w schowku Mac → Windows.
        let png = Data((0..<(400 * 1024)).map { UInt8($0 % 233) })
        try await node.sendClipboard(.image(png), to: winPeer, host: "127.0.0.1", port: winPort)
        try await waitFor(output, "CLIPIMAGE Mac (test) \(png.count) \(FerryCrypto.sha256Hex(png))")

        // Wznawianie Mac → Windows: zerwanie po 512 KiB.
        let big = Data((0..<(2 * 1024 * 1024)).map { UInt8(($0 * 13) % 256) })
        let bigFile = root.appending(path: "wideo.bin")
        try big.write(to: bigFile)
        node.testDropAfterBytes = 512 * 1024
        try await node.sendFiles([bigFile], to: winPeer, host: "127.0.0.1", port: winPort)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "win3/dl/wideo.bin")), big)
        XCTAssertLessThan(node.testBytesOnWire, Int64(big.count) + 400 * 1024, "Windows wznowił od miejsca przerwania")

        // Windows prowadzi rundę (polecenie sync), Mac odpowiada.
        try Data("nowy z Windowsa".utf8).write(to: winSync.appending(path: "drugi.txt"))
        let macPeerID = "mac-test"
        let syncOutput = try await run(["sync", "127.0.0.1", "\(node.port)", macPeerID, winSync.path], data: "win3")
        XCTAssertTrue(syncOutput.contains("SYNC OK"), syncOutput)
        XCTAssertEqual(try String(contentsOf: macSync.root.appending(path: "drugi.txt"), encoding: .utf8), "nowy z Windowsa")
    }

    @MainActor
    func testScreenAndSharedMouseBothWays() async throws {
        let macSource = FakeSource()
        let macSink = FakeSink()
        delegate.access = RemoteAccess(view: true, control: true, source: macSource, sink: macSink)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli!, "--data", root.appending(path: "win4").path, "--name", "PC (ekran)", "--yes", "--screen-test",
                             "serve", "49900", "--no-discovery"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let output = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { output.append($0.availableData) }
        try process.run()
        processes.append(process)
        try await waitFor(output, "READY ")
        let winPort = UInt16(output.text.split(separator: "\n").first { $0.hasPrefix("READY ") }!.split(separator: " ")[1])!
        let winPeer = try await node.pair(host: "127.0.0.1", port: winPort)

        // Mac ogląda Windows i steruje.
        let screen = try await node.openScreen(of: winPeer, host: "127.0.0.1", port: winPort, settings: ScreenSettings(maxWidth: 640, fps: 30, quality: 0.6), control: true)
        XCTAssertTrue(screen.control)
        XCTAssertEqual(screen.width, 640)
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { await frames.add($0) } }
        await screen.send(.move(x: 0.5, y: 0.25))
        await screen.send(.key(code: "KeyA", down: true))
        try await waitFor(output, #"INPUT {"t":"input","k":"key","code":"KeyA","down":true}"#)
        XCTAssertTrue(output.text.contains(#""k":"move","x":0.5,"y":0.25"#), output.text)
        for _ in 0..<100 where await frames.count < 3 { try await Task.sleep(nanoseconds: 20_000_000) }
        let first = await frames.frames.first
        XCTAssertTrue(first.map { String(decoding: $0.jpeg, as: UTF8.self).hasPrefix("klatka ") } ?? false)
        screen.close()
        receiving.cancel()

        // Windows ogląda Maca i steruje.
        let viewOutput = try await run(["screen", "127.0.0.1", "\(node.port)", "mac-test", "3"], data: "win4")
        XCTAssertTrue(viewOutput.contains("SCREEN 640x500 control=True"), viewOutput)
        XCTAssertEqual(viewOutput.components(separatedBy: "FRAME 640x500").count - 1, 3, viewOutput)
        XCTAssertTrue(viewOutput.contains("SCREEN OK"))
        for _ in 0..<100 where macSink.events.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Array(macSink.events.prefix(2)), [.move(x: 0.5, y: 0.25), .key(code: "KeyA", down: true)])

        // Wspólna mysz: Windows steruje Makiem i wraca.
        let kvmOutput = try await run(["kvm", "127.0.0.1", "\(node.port)", "mac-test"], data: "win4")
        XCTAssertTrue(kvmOutput.contains("LEAVE 0.25"), kvmOutput)
        XCTAssertEqual(macSink.shared?.edge, .left)

        // Wspólna mysz: Mac steruje Windowsem i wraca.
        let shared = try await node.openShared(with: winPeer, host: "127.0.0.1", port: winPort, edge: .left, position: 0.4)
        let leave = Task { await shared.waitForLeave() }
        try await shared.send(.relative(dx: 30, dy: 0))
        try await shared.send(.relative(dx: -200, dy: 5))
        let position = await leave.value
        XCTAssertEqual(position ?? 0, 0.25, accuracy: 0.001)
        try await waitFor(output, "SHARED left 0.40")
        shared.close()
        try await waitFor(output, "SHARED END")
    }

    @MainActor
    func testH264BothWays() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "testvectors/screen-h264.bin").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli!, "--data", root.appending(path: "win5").path, "--name", "PC (h264)", "--yes", "--screen-test",
                             "--h264", fixture, "serve", "49950", "--no-discovery"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let output = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { output.append($0.availableData) }
        try process.run()
        processes.append(process)
        try await waitFor(output, "READY ")
        let winPort = UInt16(output.text.split(separator: "\n").first { $0.hasPrefix("READY ") }!.split(separator: " ")[1])!
        let winPeer = try await node.pair(host: "127.0.0.1", port: winPort)

        // Windows (C#) nadaje H.264 → Mac dekoduje każdą klatkę.
        let screen = try await node.openScreen(of: winPeer, host: "127.0.0.1", port: winPort, codec: .h264, control: false)
        XCTAssertEqual(screen.codec, .h264)
        let frames = FrameCounter()
        let receiving = Task { try await screen.receiveFrames { await frames.add($0) } }
        for _ in 0..<200 where await frames.count < 20 { try await Task.sleep(nanoseconds: 20_000_000) }
        let decoder = H264Decoder()
        for (index, frame) in await frames.frames.prefix(20).enumerated() {
            let image = decoder.decode(frame.jpeg)
            XCTAssertNotNil(image, "klatka \(index) z C#")
            if let image { XCTAssertEqual(CVPixelBufferGetWidth(image), 320) }
        }
        screen.close()
        receiving.cancel()

        // Mac koduje H.264 na żywo → Windows (C#) odbiera i zapisuje → Mac dekoduje zapis.
        let source = FakeSource()
        delegate.access = RemoteAccess(view: true, control: false, source: source, sink: nil)
        let dump = root.appending(path: "dump.h264").path
        let viewOutput = try await run(["--h264-dump", dump, "screen", "127.0.0.1", "\(node.port)", "mac-test", "15"], data: "win5")
        XCTAssertTrue(viewOutput.contains("codec=H264"), viewOutput)
        let data = try Data(contentsOf: URL(fileURLWithPath: dump))
        var offset = 0, decoded = 0
        let macDecoder = H264Decoder()
        while offset + 5 <= data.count {
            let length = data[data.startIndex + offset + 1..<data.startIndex + offset + 5].reduce(0) { $0 << 8 | Int($1) }
            let frame = data[data.startIndex + offset + 5..<data.startIndex + offset + 5 + length]
            if macDecoder.decode(Data(frame)) != nil { decoded += 1 }
            offset += 5 + length
        }
        XCTAssertGreaterThanOrEqual(decoded, 15, "Wszystkie klatki przeszły przez C# bez uszkodzeń")
    }

    /// Rozszerzenia 1.4 (PROTOCOL 7) w obie strony: stan, schowek na żądanie, ekrany, rozpoznanie po adresie, gość, przeciąganie.
    @MainActor
    func testExtensions14BothWays() async throws {
        let macSource = FakeSource()
        let macSink = FakeSink()
        delegate.access = RemoteAccess(view: true, control: true, source: macSource, sink: macSink)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: dotnet)
        process.arguments = [cli!, "--data", root.appending(path: "win5").path, "--name", "PC (1.4)", "--yes", "--screen-test", "--guest",
                             "--status", "--clip", "schowek z PC ✅", "serve", "50100", "--no-discovery"]
        let pipe = Pipe()
        process.standardOutput = pipe
        let output = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { output.append($0.availableData) }
        try process.run()
        processes.append(process)
        try await waitFor(output, "READY ")
        let ready = output.text.split(separator: "\n").first { $0.hasPrefix("READY ") }!.split(separator: " ")
        let winPort = UInt16(ready[1])!
        let winPeer = try await node.pair(host: "127.0.0.1", port: winPort)

        // Mac → Windows.
        let status = try await node.status(of: winPeer, host: "127.0.0.1", port: winPort)
        XCTAssertEqual(status, PeerStatus(battery: 0.5, charging: false, cpu: 0.25, ram: 0.5, diskFree: 100, diskTotal: 1000, uptime: 3600))
        let clip = try await node.clipboard(of: winPeer, host: "127.0.0.1", port: winPort)
        XCTAssertEqual(clip, .text("schowek z PC ✅"))
        let displays = try await node.displays(of: winPeer, host: "127.0.0.1", port: winPort)
        XCTAssertEqual(displays.map(\.id), [0, 1])
        XCTAssertEqual(displays.first?.main, true)
        let found = await node.identify(host: "127.0.0.1", port: winPort)
        XCTAssertEqual(found?.id, winPeer.id)

        let file = root.appending(path: "od gościa.txt")
        try Data("gość".utf8).write(to: file)
        try await node.sendFiles([file], to: .guest(id: winPeer.id, name: "PC", platform: "windows"), host: "127.0.0.1", port: winPort)
        try await waitFor(output, "TRANSFER IN Finished")
        XCTAssertEqual(try String(contentsOf: root.appending(path: "win5/dl/od gościa.txt"), encoding: .utf8), "gość")

        // Folder paczki wspólny dla obu stron (ten sam katalog tymczasowy) — resztki z poprzedniego uruchomienia zmieniłyby nazwę pliku.
        let dragFolder = FerryNode.dragFolder("mac-batch-1")!
        try? FileManager.default.removeItem(at: dragFolder)
        defer { try? FileManager.default.removeItem(at: dragFolder) }
        let shared = try await node.openShared(with: winPeer, host: "127.0.0.1", port: winPort, edge: .left, position: 0.5)
        XCTAssertTrue(shared.canDrag)
        try await shared.sendDrag(batch: "mac-batch-1", names: ["przeciągnięty.txt"])
        try await waitFor(output, "DRAG mac-batch-1 przeciągnięty.txt")
        let dragged = root.appending(path: "przeciągnięty.txt")
        try Data("drag".utf8).write(to: dragged)
        try await node.sendFiles([dragged], to: winPeer, host: "127.0.0.1", port: winPort, dragBatch: "mac-batch-1")
        try await waitFor(output, "DRAGGED mac-batch-1 przeciągnięty.txt")
        shared.close()

        // Windows → Mac.
        delegate.status = PeerStatus(battery: nil, cpu: 0.1, ram: 0.2, diskFree: 5, diskTotal: 10, uptime: 60)
        let winStatus = try await run(["status", "127.0.0.1", "\(node.port)", "mac-test"], data: "win5")
        XCTAssertTrue(winStatus.contains(#""cpu":0.1"#) && !winStatus.contains("battery"), winStatus)
        delegate.pull = .content(.text("schowek z Maca"))
        let winClip = try await run(["clip-get", "127.0.0.1", "\(node.port)", "mac-test"], data: "win5")
        XCTAssertTrue(winClip.contains("CLIPGET text"), winClip)
        let winDisplays = try await run(["displays", "127.0.0.1", "\(node.port)", "mac-test"], data: "win5")
        XCTAssertTrue(winDisplays.contains("DISPLAYS 0:1920x1080:main,1:1080x1920:side"), winDisplays)

        node.guestAllowed = { true }
        let winGuest = try await run(["guest-send", "127.0.0.1", "\(node.port)", "mac-test", file.path], data: "win5")
        XCTAssertTrue(winGuest.contains("GUEST OK"), winGuest)
        XCTAssertEqual(try String(contentsOf: root.appending(path: "mac-dl/od gościa.txt"), encoding: .utf8), "gość")

        let winDrag = try await run(["kvm-drag", "127.0.0.1", "\(node.port)", "mac-test", dragged.path], data: "win5")
        XCTAssertTrue(winDrag.contains("DRAG OK canDrag=True"), winDrag)
        XCTAssertEqual(macSink.drags.first?.names, ["przeciągnięty.txt"])
        for _ in 0..<100 where delegate.drags.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(delegate.drags.first?.1.map(\.lastPathComponent), ["przeciągnięty.txt"])
        if let folder = delegate.drags.first?.1.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: folder) }
    }

    @MainActor
    func testMacPairsWithWindows() async throws {
        let (winPort, output) = try serve(data: "win2", port: 49700)
        let peer = try await node.pair(host: "127.0.0.1", port: winPort)
        XCTAssertEqual(peer.platform, "windows")
        XCTAssertEqual(peer.name, "PC (serwer)")
        try await waitFor(output, "PAIRED mac-test")
        try await node.sendClipboard("po parowaniu", to: peer, host: "127.0.0.1", port: winPort)
        try await waitFor(output, #"CLIP Mac (test) "po parowaniu""#)
    }
}

/// Wyjście procesu zbierane w tle.
final class OutputBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
