import XCTest
@testable import Ferry

/// FSEvents dla Ferry Sync: zapis pliku w podfolderze zgłasza zmianę.
final class FolderWatcherTests: XCTestCase {
    @MainActor
    func testReportsFileWrittenInSubfolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-watch-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appending(path: "PC"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var changes = 0
        let watcher = FolderWatcher(root: root, latency: 0.1) { changes += 1 }
        defer { watcher.stop() }
        XCTAssertTrue(watcher.isRunning)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        try Data("x".utf8).write(to: root.appending(path: "PC/plik.txt"))
        let deadline = Date().addingTimeInterval(5)
        while changes == 0, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertGreaterThan(changes, 0)
    }
}
