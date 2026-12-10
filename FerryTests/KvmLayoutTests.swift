import XCTest
@testable import Ferry

/// Te same przypadki co KvmLayoutTests.cs.
final class KvmLayoutTests: XCTestCase {
    // Dwa monitory: główny 1920×1080 i po prawej wyższy 1440×2560 (pionowo), wyrównane do góry.
    private let main = Box(0, 0, 1920, 1080), side = Box(1920, 0, 1440, 2560)
    private var monitors: [Box] { [main, side] }

    func testSnapsToNearestFreeEdgeWithoutOverlap() throws {
        // Upuszczony trochę na prawo od bocznego monitora — przykleja się do jego prawej krawędzi.
        var layout = try XCTUnwrap(KvmLayout.snap(monitors, Box(3500, 300, 1920, 1080)))
        XCTAssertEqual(layout.monitor, side)
        XCTAssertEqual(layout.edge, .right)
        XCTAssertEqual(layout.remote, Box(3360, 300, 1920, 1080))

        // Pod głównym — dolna krawędź głównego (nie nachodzi na boczny).
        layout = try XCTUnwrap(KvmLayout.snap(monitors, Box(0, 1250, 1600, 900)))
        XCTAssertEqual(layout.monitor, main)
        XCTAssertEqual(layout.edge, .bottom)
        XCTAssertEqual(layout.remote.y, 1080)
        XCTAssertFalse(monitors.contains { $0.overlaps(layout.remote) })
    }

    func testSharedEdgeBetweenMonitorsIsNeverChosen() throws {
        // Środek między monitorami: prawa krawędź głównego jest zajęta przez boczny.
        let layout = try XCTUnwrap(KvmLayout.snap(monitors, Box(1500, 200, 800, 600)))
        XCTAssertFalse(layout.monitor == main && layout.edge == .right)
        XCTAssertFalse(monitors.contains { $0.overlaps(layout.remote) })
    }

    func testExitOnlyThroughSharedSegmentAndEntryMapsBack() throws {
        let layout = KvmLayout(monitor: side, edge: .right, remote: Box(3360, 1000, 1920, 1080))
        XCTAssertNil(layout.exit(x: 3359, y: 500))   // przy krawędzi, ale nad drugim komputerem
        XCTAssertNil(layout.exit(x: 3000, y: 1500))  // nie przy krawędzi
        XCTAssertEqual(try XCTUnwrap(layout.exit(x: 3359, y: 1540)), 0.5, accuracy: 0.001)
        let point = layout.entry(position: 0.5, inset: 40)
        XCTAssertEqual(point.x, 3359 - 40)
        XCTAssertEqual(point.y, 1540)
        // Pozycja spoza wspólnego odcinka trafia na jego koniec.
        XCTAssertEqual(layout.entry(position: -1, inset: 0).y, 1000)
    }

    func testWholeDesktopMatchesOldBehavior() throws {
        let layout = KvmLayout.whole(Box(0, 0, 3360, 2560), edge: .left)
        XCTAssertEqual(try XCTUnwrap(layout.exit(x: 0, y: 640)), 0.25, accuracy: 0.001)
        let point = layout.entry(position: 0.5, inset: 40)
        XCTAssertEqual(point.x, 40)
        XCTAssertEqual(point.y, 1280)
    }

    func testCodableRoundTrip() throws {
        let layout = KvmLayout(monitor: main, edge: .top, remote: Box(100, -900, 1600, 900))
        let decoded = try JSONDecoder().decode(KvmLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(decoded, layout)
    }
}
