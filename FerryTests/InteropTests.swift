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
