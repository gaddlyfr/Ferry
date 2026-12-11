import XCTest
@testable import Ferry

/// Aktualizacja: gdzie instalować i podmiana pakietu.
final class UpdateInstallerTests: XCTestCase {
    func testTargetOutsideTranslocation() {
        let normal = URL(fileURLWithPath: "/Applications/Ferry.app")
        XCTAssertEqual(UpdateInstaller.installTarget(for: normal), normal)
        // Uruchomiona prosto z Pobranych: macOS daje kopię tylko do odczytu — instalujemy do Aplikacji.
        let translocated = URL(fileURLWithPath: "/private/var/folders/xy/T/AppTranslocation/1234-ABCD/d/Ferry.app")
        let target = UpdateInstaller.installTarget(for: translocated)
        XCTAssertEqual(target.lastPathComponent, "Ferry.app")
        XCTAssertTrue(target.path == "/Applications/Ferry.app" || target.path.hasSuffix("/Applications/Ferry.app"))
        XCTAssertFalse(target.path.contains("AppTranslocation"))
    }

    func testReplaceKeepsNewAndRemovesOld() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "App.app"), fresh = root.appending(path: "new/App.app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try Data("stara".utf8).write(to: target.appending(path: "v"))
        try Data("nowa".utf8).write(to: fresh.appending(path: "v"))
        _ = try UpdateInstaller.replace(target: target, with: fresh, moveOldToTrash: false)
        XCTAssertEqual(try String(contentsOf: target.appending(path: "v"), encoding: .utf8), "nowa")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "App.app.old").path), "Bez Kosza: stara obok")
    }

    func testMoveToApplicationsOnlyOutsideApplications() {
        let home = URL(fileURLWithPath: "/Users/test")
        XCTAssertFalse(MoveToApplications.needsMove(URL(fileURLWithPath: "/Applications/Ferry.app"), home: home))
        XCTAssertFalse(MoveToApplications.needsMove(URL(fileURLWithPath: "/Users/test/Applications/Ferry.app"), home: home))
        XCTAssertTrue(MoveToApplications.needsMove(URL(fileURLWithPath: "/Users/test/Downloads/Ferry.app"), home: home))
        XCTAssertTrue(MoveToApplications.needsMove(URL(fileURLWithPath: "/private/var/folders/x/T/AppTranslocation/AB/d/Ferry.app"), home: home))
        XCTAssertFalse(MoveToApplications.needsMove(URL(fileURLWithPath: "/Users/test/Library/Developer/Xcode/DerivedData/F/Build/Products/Debug/Ferry.app"), home: home))
        XCTAssertEqual(MoveToApplications.originalLocation(of: URL(fileURLWithPath: "/Users/test/Downloads/Ferry.app"))?.path, "/Users/test/Downloads/Ferry.app")
    }

    func testMoveCopiesToTargetAndTrashesOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ferry-move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Pobrane/Test.app"), target = root.appending(path: "Aplikacje/Test.app")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("app".utf8).write(to: source.appending(path: "v"))
        let saved = Trash.move
        var trashed: [URL] = []
        Trash.move = { trashed.append($0); try? FileManager.default.removeItem(at: $0) }
        defer { Trash.move = saved }
        let moved = try MoveToApplications.move(source, to: target)
        XCTAssertEqual(moved, target)
        XCTAssertEqual(try String(contentsOf: target.appending(path: "v"), encoding: .utf8), "app")
        XCTAssertEqual(trashed.map(\.lastPathComponent), ["Test.app"], "Oryginał z Pobranych do Kosza")
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }
}
