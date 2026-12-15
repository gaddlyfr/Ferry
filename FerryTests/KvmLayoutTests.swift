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

    // MARK: Kilka ekranów drugiego komputera (1.8.7)

    /// PC z dwoma monitorami obok siebie (1920×1080 każdy), Mac 1440×900 — grupa przykleja się lewym monitorem PC do prawej krawędzi Maca.
    func testGroupSnapsWithItsNearestMonitorAndKeepsShape() throws {
        let mac = [Box(0, 0, 1440, 900)]
        let pc = [DisplayInfo(id: 0, name: "Główny", width: 1920, height: 1080, main: true, frame: Box(0, 0, 1920, 1080)),
                  DisplayInfo(id: 1, name: "Ekran 2", width: 1920, height: 1080, main: false, frame: Box(1920, 0, 1920, 1080))]
        let group = try XCTUnwrap(KvmLayout.group(of: pc, mainHeight: 900, anchor: nil, x: 1500, y: 0))
        XCTAssertEqual(group.map(\.box), [Box(1500, 0, 1600, 900), Box(3100, 0, 1600, 900)], "Skala: wysokość głównego = 900")
        let snapped = try XCTUnwrap(KvmLayout.snapGroup(mac, group))
        XCTAssertEqual(snapped.layout.edge, .right)
        XCTAssertEqual(snapped.layout.display, 0)
        XCTAssertEqual(snapped.layout.remote, Box(1440, 0, 1600, 900))
        XCTAssertEqual(snapped.dx, -60)
        // Ten sam układ z drugim monitorem PC po lewej stronie Maca: przylega ekran 1 (jego prawa krawędź).
        let left = try XCTUnwrap(KvmLayout.group(of: pc, mainHeight: 900, anchor: 1, x: -1700, y: 50))
        let snappedLeft = try XCTUnwrap(KvmLayout.snapGroup(mac, left))
        XCTAssertEqual(snappedLeft.layout.edge, .left)
        XCTAssertEqual(snappedLeft.layout.display, 1)
        XCTAssertEqual(snappedLeft.layout.remote.right, 0)
    }

    /// Żaden monitor grupy nie może nachodzić na monitory tego komputera.
    func testGroupNeverOverlapsLocalMonitors() throws {
        let monitors = [Box(0, 0, 1440, 900), Box(1440, 0, 1920, 1080)]
        let group: [(id: Int?, box: Box)] = [(0, Box(1000, 950, 1600, 900)), (1, Box(2600, 950, 1600, 900))]
        let snapped = try XCTUnwrap(KvmLayout.snapGroup(monitors, group))
        let moved = group.map { Box($0.box.x + snapped.dx, $0.box.y + snapped.dy, $0.box.w, $0.box.h) }
        XCTAssertFalse(moved.contains { r in monitors.contains { $0.overlaps(r) } })
        XCTAssertTrue(moved.contains(snapped.layout.remote))
    }

    /// Starsza wersja bez położeń ekranów → nil (edytor pokazuje jeden prostokąt jak dawniej).
    func testGroupNeedsFrames() {
        XCTAssertNil(KvmLayout.group(of: [DisplayInfo(id: 0, name: "A", width: 1920, height: 1080, main: true)], mainHeight: 900, anchor: nil, x: 0, y: 0))
    }

    func testDisplayFrameRoundTripAndOldLayoutDecodes() throws {
        let info = DisplayInfo(id: 1, name: "Ekran 2", width: 3840, height: 2160, main: false, frame: Box(-1920, -200, 1920, 1080))
        XCTAssertEqual(DisplayInfo.parseList(["list": [info.json]]), [info])
        XCTAssertNil(DisplayInfo.parseList(["list": [["id": 0, "name": "A", "w": 1, "h": 1, "main": true, "frame": [0, 0, 0, 5]]]]).first?.frame)
        let old = #"{"monitor":{"x":0,"y":0,"w":1440,"h":900},"edge":"right","remote":{"x":1440,"y":0,"w":1600,"h":900}}"#
        XCTAssertNil(try JSONDecoder().decode(KvmLayout.self, from: Data(old.utf8)).display)
    }

    /// Strona sterowana z dwoma ekranami (lewy = wjazd): ruch na drugi ekran nie oddaje kursora, krawędź wjazdu — oddaje.
    func testSharedGeometryWithTwoDisplays() {
        let entry = CGRect(x: 0, y: 0, width: 1920, height: 1080), second = CGRect(x: 1920, y: 200, width: 1280, height: 720)
        let displays = [entry, second]
        XCTAssertNil(SharedGeometry.leave(edge: .right, entry: entry, displays: displays, target: CGPoint(x: 2000, y: 500)), "Na drugim ekranie")
        XCTAssertEqual(SharedGeometry.leave(edge: .left, entry: entry, displays: displays, target: CGPoint(x: -1, y: 270)) ?? 0, 0.25, accuracy: 0.001)
        XCTAssertNil(SharedGeometry.leave(edge: .left, entry: entry, displays: displays, target: CGPoint(x: 500, y: 500)))
        // Martwy róg (prawy górny, nad drugim ekranem) — kursor zostaje na ekranie, na którym był.
        XCTAssertEqual(SharedGeometry.clamp(CGPoint(x: 1950, y: 100), current: CGPoint(x: 1910, y: 100), displays: displays), CGPoint(x: 1919, y: 100))
        XCTAssertEqual(SharedGeometry.clamp(CGPoint(x: 1950, y: 300), current: CGPoint(x: 1910, y: 300), displays: displays), CGPoint(x: 1950, y: 300))
    }

    func testEdgeGateWithoutProtectionAllowsAtOnce() {
        var gate = EdgeGate()
        let layout = KvmLayout.whole(Box(0, 0, 1920, 1080), edge: .right)
        XCTAssertTrue(gate.allows(layout, x: 1919, y: 0))
    }

    func testEdgeGateDeadCorners() {
        var gate = EdgeGate(cornerMargin: EdgeGate.corner)
        let layout = KvmLayout.whole(Box(0, 0, 1920, 1080), edge: .right)
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 5), "Górny róg")
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 1070), "Dolny róg")
        XCTAssertTrue(gate.allows(layout, x: 1919, y: 540))
        let top = KvmLayout.whole(Box(0, 0, 1920, 1080), edge: .top)
        XCTAssertFalse(gate.allows(top, x: 1900, y: 0), "Prawy górny róg przy górnej krawędzi")
        XCTAssertTrue(gate.allows(top, x: 900, y: 0))
    }

    func testEdgeGateNeedsPushForDelay() {
        var gate = EdgeGate(delay: 0.3)
        let layout = KvmLayout.whole(Box(0, 0, 1920, 1080), edge: .right)
        let start = Date()
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start))
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start + 0.1))
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start + 0.2))
        XCTAssertTrue(gate.allows(layout, x: 1919, y: 500, now: start + 0.31), "Docisk trwał dość długo")
        // Przerwa w dociskaniu: odliczanie od nowa.
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start + 2))
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start + 2.6), "Po przerwie > 0,25 s liczy od nowa")
        XCTAssertFalse(gate.allows(layout, x: 1919, y: 500, now: start + 2.7))
        XCTAssertTrue(gate.allows(layout, x: 1919, y: 500, now: start + 2.95))
    }
}
