import XCTest
@testable import Ferry

/// Kolejka zdarzeń sterowania: kolejność i łączenie ruchów, gdy wysyłka nie nadąża.
final class InputPumpTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [InputEvent] = []
        var events: [InputEvent] { lock.withLock { list } }
        func add(_ event: InputEvent) { lock.withLock { list.append(event) } }
    }

    func testOrderKeptAndMovesMerged() async throws {
        let recorder = Recorder()
        let gate = AsyncLock()
        await gate.lock()
        let pump = InputPump { event in
            await gate.lock()
            recorder.add(event)
            gate.unlock()
        }
        // Pierwsze zdarzenie utknie w wysyłce, reszta czeka w kolejce i się łączy.
        pump.push(.key(code: "KeyA", down: true))
        try await Task.sleep(nanoseconds: 50_000_000)
        pump.push(.relative(dx: 1, dy: 2))
        pump.push(.relative(dx: 3, dy: 4))
        pump.push(.button(0, down: true))
        pump.push(.move(x: 0.1, y: 0.1))
        pump.push(.move(x: 0.2, y: 0.3))
        pump.push(.scroll(dx: 0, dy: 0.25))
        pump.push(.scroll(dx: 0, dy: 0.5))
        pump.push(.button(0, down: false))
        gate.unlock()
        for _ in 0..<100 where recorder.events.count < 6 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(recorder.events, [.key(code: "KeyA", down: true), .relative(dx: 4, dy: 6), .button(0, down: true),
                                         .move(x: 0.2, y: 0.3), .scroll(dx: 0, dy: 0.75), .button(0, down: false)])
        pump.finish()
    }

    func testStopsAfterSendError() async throws {
        let recorder = Recorder()
        let pump = InputPump { event in
            recorder.add(event)
            throw FerryError.connectionClosed
        }
        pump.push(.key(code: "KeyA", down: true))
        try await Task.sleep(nanoseconds: 50_000_000)
        pump.push(.key(code: "KeyB", down: true))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recorder.events, [.key(code: "KeyA", down: true)])
    }
}
