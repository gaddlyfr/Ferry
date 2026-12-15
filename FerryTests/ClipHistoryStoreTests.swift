import XCTest
@testable import Ferry

/// Historia schowka na dysku: tekst i formatowanie wracają, obrazki nie są zapisywane, plik tylko dla właściciela.
final class ClipHistoryStoreTests: XCTestCase {
    func testRoundTripWithoutImages() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "ferry-clip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipHistoryStore(directory: directory)
        let rich = RichText(text: "Ważne", rtf: Data("{\\rtf1 Ważne}".utf8), html: nil)
        store.save([ClipItem(content: .text("adres"), from: "PC", date: Date(timeIntervalSince1970: 100)),
                    ClipItem(content: .image(Data([1, 2, 3])), from: nil, date: Date()),
                    ClipItem(content: .rich(rich), from: nil, date: Date(timeIntervalSince1970: 200))])
        let loaded = store.load()
        XCTAssertEqual(loaded.map(\.content), [.text("adres"), .rich(rich)])
        XCTAssertEqual(loaded.first?.from, "PC")
        let permissions = try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        store.remove()
        XCTAssertTrue(store.load().isEmpty)
    }
}
