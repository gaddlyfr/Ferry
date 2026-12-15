import XCTest
@testable import Ferry

/// Wspólna mysz z kilkoma komputerami (2.3): przeniesienie starych ustawień i wolne krawędzie dla nowych.
final class SharedMouseSettingsTests: XCTestCase {
    @MainActor
    private func makeModel(_ setup: (UserDefaults) -> Void) -> (FerryModel, UserDefaults, URL) {
        let support = FileManager.default.temporaryDirectory.appending(path: "ferry-shared-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: "ferry.shared.\(UUID().uuidString)")!
        defaults.set(true, forKey: "welcomeDone")
        setup(defaults)
        return (FerryModel(defaults: defaults, dataDirectory: support), defaults, support)
    }

    @MainActor
    func testLegacySingleComputerIsMigrated() throws {
        let legacy = KvmLayout(monitor: Box(0, 0, 1920, 1080), edge: .left, remote: Box(-1600, 0, 1600, 1000))
        let (model, defaults, support) = makeModel { defaults in
            defaults.set("pc-1", forKey: "sharedPeerID")
            defaults.set("top", forKey: "sharedEdge")
            defaults.set(try! JSONEncoder().encode(legacy), forKey: "kvmLayout")
        }
        defer { try? FileManager.default.removeItem(at: support) }
        XCTAssertEqual(model.sharedPeerIDs, ["pc-1"])
        XCTAssertEqual(model.sharedPeerID, "pc-1")
        XCTAssertEqual(model.sharedEdge(for: "pc-1"), .left, "Krawędź z zapisanego układu")
        XCTAssertEqual(defaults.stringArray(forKey: "sharedPeerIDs"), ["pc-1"], "Przeniesione od razu zapisane")

        // Zmiana krawędzi po przeniesieniu nie jest nadpisywana starymi ustawieniami przy następnym uruchomieniu.
        model.setSharedEdge(.bottom, for: "pc-1")
        let again = FerryModel(defaults: defaults, dataDirectory: support)
        XCTAssertEqual(again.sharedEdge(for: "pc-1"), .bottom)
    }

    @MainActor
    func testNewComputerGetsFreeEdge() throws {
        let (model, _, support) = makeModel { _ in }
        defer { try? FileManager.default.removeItem(at: support) }
        model.setSharing(true, with: "pc-1")
        model.setSharing(true, with: "mac-2")
        XCTAssertEqual(model.sharedPeerIDs, ["pc-1", "mac-2"])
        XCTAssertEqual(model.sharedEdge(for: "pc-1"), .right)
        XCTAssertEqual(model.sharedEdge(for: "mac-2"), .left, "Drugi komputer — następna wolna krawędź")
        model.setSharing(false, with: "pc-1")
        XCTAssertEqual(model.sharedPeerIDs, ["mac-2"])
        XCTAssertEqual(model.sharedPeerID, "mac-2")
    }
}
