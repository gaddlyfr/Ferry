import XCTest
@testable import Ferry

/// Aktualizacja: gdzie instalować i podmiana pakietu.
final class UpdateInstallerTests: XCTestCase {
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appending(path: "UpdateInstallerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    /// Minimalna aplikacja podpisana ad hoc, spakowana jak w wydaniach (ditto --keepParent).
    private func makeZip(bundleID: String, version: String) throws -> URL {
        let folder = work.appending(path: "build-\(UUID().uuidString)")
        let app = folder.appending(path: "Test.app")
        let macOS = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version,
                                    "CFBundleExecutable": "Test", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appending(path: "Test"))
        try UpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        let zip = folder.appending(path: "Test.zip")
        try UpdateInstaller.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        return zip
    }

    func testReplacingWithoutTrashCleansUpStaging() throws {
        let target = work.appending(path: "Test.app")
        let source = work.appending(path: "New.app")
        try Data("old".utf8).write(to: target)
        try Data("new".utf8).write(to: source)
        _ = try UpdateInstaller.replace(target: target, with: source, moveOldToTrash: false)
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), ["Test.app"])
    }

    func testFailedStagingPreservesInstalledApp() throws {
        let target = work.appending(path: "Test.app")
        try Data("old".utf8).write(to: target)
        XCTAssertThrowsError(try UpdateInstaller.replace(target: target, with: work.appending(path: "Missing.app"),
                                                          moveOldToTrash: false))
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), ["Test.app"])
    }

    /// Wersja po aktualizacji w tym samym miejscu ma być nowa, nawet gdy proces wcześniej
    /// odczytał starą (Bundle(url:) trzyma ją w pamięci — przez to Orbit pokazywał dalej „Aktualizuj”).
    func testInstalledVersionIsFreshAfterInPlaceUpdate() async throws {
        let old = try makeZip(bundleID: "com.local.test", version: "1.0.0")
        let target = work.appending(path: "Applications/Test.app")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try UpdateInstaller.run("/usr/bin/ditto", ["-x", "-k", old.path, target.deletingLastPathComponent().path])
        _ = Bundle(url: target)?.infoDictionary // tak jak wcześniejsze odświeżenie listy w Orbit
        XCTAssertEqual(BundleInfo(appURL: target)?.version, "1.0.0")

        let new = try makeZip(bundleID: "com.local.test", version: "1.1.0")
        _ = try await UpdateInstaller.install(from: new, expectedVersion: "1.1.0", bundleID: "com.local.test",
                                              target: target, moveOldToTrash: false)
        XCTAssertEqual(BundleInfo(appURL: target)?.version, "1.1.0")
        XCTAssertEqual(BundleInfo(appURL: target)?.bundleID, "com.local.test")
    }

    /// Suma SHA-256 z GitHuba: zgodna — instalacja; inna — odrzucenie bez ruszania starej wersji.
    func testChecksFileDigest() async throws {
        let target = work.appending(path: "Test.app")
        try Data("old".utf8).write(to: target)
        let zip = try makeZip(bundleID: "com.local.test", version: "1.1.0")
        do {
            _ = try await UpdateInstaller.install(from: zip, expectedVersion: "1.1.0", bundleID: "com.local.test", target: target,
                                                  moveOldToTrash: false, sha256: String(repeating: "0", count: 64))
            XCTFail("Powinno odrzucić paczkę z inną sumą")
        } catch let error as UpdateInstaller.InstallError {
            XCTAssertEqual(error, .badChecksum)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        let digest = try UpdateInstaller.sha256Hex(of: zip)
        _ = try await UpdateInstaller.install(from: zip, expectedVersion: "1.1.0", bundleID: "com.local.test", target: target,
                                              moveOldToTrash: false, sha256: digest.uppercased())
        XCTAssertEqual(BundleInfo(appURL: target)?.version, "1.1.0")

        let json = #"{"tag_name":"v1.1.0","html_url":"https://github.com/gaddlyfr/Ferry/releases/tag/v1.1.0","assets":[{"name":"Ferry.zip","browser_download_url":"https://github.com/gaddlyfr/Ferry/releases/download/v1.1.0/Ferry.zip","digest":"sha256:ABCDEF"}]}"#
        XCTAssertEqual(try GitHubReleaseFetcher.parse(Data(json.utf8)).sha256, "abcdef")
    }

    func testRejectsWrongBundleAndVersion() async throws {
        let target = work.appending(path: "Test.app")
        try Data("old".utf8).write(to: target)
        let other = try makeZip(bundleID: "com.evil.app", version: "1.1.0")
        do {
            _ = try await UpdateInstaller.install(from: other, expectedVersion: "1.1.0", bundleID: "com.local.test", target: target, moveOldToTrash: false)
            XCTFail("Powinno odrzucić inną aplikację")
        } catch let error as UpdateInstaller.InstallError {
            XCTAssertEqual(error, .wrongBundle("com.evil.app"))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
        let older = try makeZip(bundleID: "com.local.test", version: "1.0.0")
        do {
            _ = try await UpdateInstaller.install(from: older, expectedVersion: "1.1.0", bundleID: "com.local.test", target: target, moveOldToTrash: false)
            XCTFail("Powinno odrzucić inną wersję")
        } catch let error as UpdateInstaller.InstallError {
            XCTAssertEqual(error, .wrongVersion("1.0.0"))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("old".utf8))
    }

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
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "App.app.old").path))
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
