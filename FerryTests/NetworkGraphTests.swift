import XCTest
import simd
@testable import Ferry

/// Okno „Sieć”: budowa grafu i układ na siłach.
final class NetworkGraphTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/Ferry Sync")

    private func devices() -> [DeviceItem] {
        [DeviceItem(id: "pc", name: "PC", platform: "windows", paired: true, online: true),
         DeviceItem(id: "air", name: "Air", platform: "mac", paired: true, online: false),
         DeviceItem(id: "obcy", name: "Obcy", platform: "windows", paired: false, online: false)]
    }

    private func entry(_ peer: String, incoming: Bool, _ paths: [String], ok: Bool = true, minutes: Double = 0) -> HistoryEntry {
        HistoryEntry(id: UUID(), date: Date(timeIntervalSince1970: 1_000_000 + minutes * 60), peerID: peer, peerName: peer, incoming: incoming,
                     files: paths.count, bytes: 1, paths: paths, ok: ok, error: nil, seconds: 1)
    }

    func testBuildsDevicesSyncFolderAndHistory() {
        let files = [NetworkGraph.SyncFile(path: "a.txt", size: 10), NetworkGraph.SyncFile(path: "Zdjęcia/1.jpg", size: 2000),
                     NetworkGraph.SyncFile(path: "Zdjęcia/2.jpg", size: 3000)]
        let history = [entry("pc", incoming: true, ["/d/raport.pdf", "/d/raport.pdf"]), entry("pc", incoming: false, ["/x/wyslany.zip"]),
                       entry("pc", incoming: true, ["/d/zly.bin"], ok: false), entry("nieznany", incoming: true, ["/d/z.txt"])]
        let graph = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root, files: files)], history: history)
        XCTAssertEqual(graph.nodes.first?.kind, .me)
        // Niesparowany poza siecią nie jest pokazywany.
        XCTAssertEqual(graph.nodes.compactMap { if case .device = $0.kind { $0.label } else { nil } }, ["Air", "PC", "nieznany"])
        XCTAssertEqual(graph.deviceCount, 3)
        XCTAssertNotNil(graph.index(of: "sync:pc"))
        XCTAssertNotNil(graph.index(of: "sync:pc/Zdjęcia"))
        // Jedna kulka na element: plik „a.txt” i podfolder „Zdjęcia” (2 pliki, 5000 B) — bez kulek plików z podfolderu.
        XCTAssertEqual(graph.nodes.filter { $0.kind == .syncFile }.map(\.label), ["a.txt"])
        XCTAssertNil(graph.index(of: "syncf:pc:Zdjęcia/1.jpg"))
        let photos = graph.nodes[graph.index(of: "sync:pc/Zdjęcia")!]
        XCTAssertEqual(photos.itemCount, 2)
        XCTAssertEqual(photos.size, 5000)
        // Wspólny folder łączy Maca i PC.
        let sync = graph.index(of: "sync:pc")!, pc = graph.index(of: "dev:pc")!
        XCTAssertTrue(graph.links.contains { ($0.a == pc && $0.b == sync) || ($0.a == sync && $0.b == pc) })
        // Historia: tylko udane, bez powtórek; komputer spoza listy („nieznany”) pojawia się z historii, na szaro.
        XCTAssertNotNil(graph.index(of: "dev:nieznany"))
        XCTAssertTrue(graph.isOffline("nieznany"))
        XCTAssertEqual(graph.nodes.filter { $0.kind == .received }.map(\.label), ["raport.pdf", "z.txt"])
        XCTAssertEqual(graph.nodes.filter { $0.kind == .sent }.map(\.label), ["wyslany.zip"])
        XCTAssertEqual(graph.fileCount, 4)
        // Każdy komputer ma swój kolor, pliki — kolor swojego komputera (wysłane jaśniejsze).
        XCTAssertEqual(graph.deviceIDs, ["air", "pc", "nieznany"])
        let pcColor = GraphPalette.hex(for: graph.nodes[pc], in: graph)
        XCTAssertNotEqual(pcColor, GraphPalette.hex(for: graph.nodes[graph.index(of: "dev:air")!], in: graph))
        XCTAssertEqual(GraphPalette.hex(for: graph.nodes.first { $0.kind == .received }!, in: graph), pcColor)
        XCTAssertEqual(GraphPalette.hex(for: graph.nodes.first { $0.kind == .sent }!, in: graph), GraphPalette.lighter(pcColor, 0.4))
        XCTAssertEqual(GraphPalette.lighter(0x000000, 0.5), 0x808080)
        // Własny kolor komputera zmienia też kolor jego plików.
        let custom = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root, files: files)], history: history,
                                        customColors: ["pc": 0x112233])
        XCTAssertEqual(GraphPalette.hex(for: custom.nodes[custom.index(of: "dev:pc")!], in: custom), 0x112233)
        XCTAssertEqual(GraphPalette.hex(for: custom.nodes.first { $0.kind == .received }!, in: custom), 0x112233)
        XCTAssertEqual(GraphPalette.decode(GraphPalette.encode(["pc": 0x112233])), ["pc": 0x112233])
        XCTAssertEqual(GraphPalette.decode("zepsute"), [:])
        // Kolor komputera na stałe: nowy komputer (alfabetycznie wcześniej) nie zmienia kolorów pozostałych.
        let slots = graph.colorSlots
        var more = devices()
        more.append(DeviceItem(id: "aaa", name: "Aaa nowy", platform: "mac", paired: true, online: true))
        let later = NetworkGraph.build(meName: "Mac", devices: more, syncFolders: [], history: [], colorSlots: slots)
        XCTAssertEqual(later.colorSlot(of: "pc"), slots["pc"])
        XCTAssertEqual(later.colorSlot(of: "air"), slots["air"])
        XCTAssertFalse(slots.values.contains(later.colorSlot(of: "aaa")!), "Nowy dostaje wolny kolor")
        // Poza siecią: komputer i jego pliki szare; komputer znany tylko z historii też jest (szary).
        let air = graph.nodes[graph.index(of: "dev:air")!]
        XCTAssertTrue(graph.isOffline("air"))
        XCTAssertNotEqual(GraphPalette.hex(for: air, in: graph), GraphPalette.deviceHex("air", in: graph))
        XCTAssertFalse(graph.isOffline("pc"))
        let sun = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [], history: [],
                                     customColors: [GraphPalette.meKey: 0x445566])
        XCTAssertEqual(GraphPalette.hex(for: sun.nodes[0], in: sun), 0x445566)
        XCTAssertEqual(GraphPalette.hex(for: graph.nodes[0], in: graph), GraphPalette.me)
        XCTAssertEqual(graph.links.count, graph.nodes.count) // drzewo (n−1) + dodatkowe połączenie folderu z PC
    }

    func testGroupLinksMacAndMembers() throws {
        let group = NetworkGraph.GroupInfo(id: "g1", name: "Biuro", memberIDs: ["pc", "air", "nieznany"])
        let graph = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [], history: [], groups: [group])
        let index = try XCTUnwrap(graph.index(of: "group:g1"))
        XCTAssertEqual(graph.nodes[index].label, "Biuro")
        XCTAssertEqual(graph.nodes[index].kind, .group(locked: false))
        XCTAssertEqual(graph.groupCount, 1)
        var linked: Set<String> = []
        for link in graph.links where link.a == index || link.b == index {
            linked.insert(graph.nodes[link.a == index ? link.b : link.a].id)
        }
        // Ten Mac i członkowie widoczni w grafie (komputer spoza listy urządzeń — bez kulki i bez połączenia).
        XCTAssertEqual(linked, ["me", "dev:pc", "dev:air"])
        let hidden = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [], history: [], groups: [group], showGroups: false)
        XCTAssertNil(hidden.index(of: "group:g1"))
    }

    func testGroupHistoryHangsOnGroup() throws {
        var toPC = entry("pc", incoming: false, ["/x/raport.pdf"])
        toPC.groupID = "g1"
        var toAir = entry("air", incoming: false, ["/x/raport.pdf"])
        toAir.groupID = "g1"
        let plain = entry("pc", incoming: true, ["/x/zwykly.txt"])
        let group = NetworkGraph.GroupInfo(id: "g1", name: "Biuro", memberIDs: ["pc", "air"])
        let graph = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [], history: [toPC, toAir, plain], groups: [group])
        let groupIndex = try XCTUnwrap(graph.index(of: "group:g1"))
        let file = try XCTUnwrap(graph.index(of: "gout:g1:/x/raport.pdf"))
        XCTAssertEqual(graph.parent(of: file), groupIndex, "Plik wysłany do grupy wisi przy grupie")
        XCTAssertEqual(graph.nodes.count { $0.label == "raport.pdf" }, 1, "Jedna kulka, choć poszło do dwóch członków")
        XCTAssertNotNil(graph.index(of: "in:pc:/x/zwykly.txt"), "Zwykła przesyłka dalej przy komputerze")
        // Grupy ukryte — przesyłki wracają do komputerów.
        let hidden = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [], history: [toPC, toAir], groups: [group],
                                        showGroups: false)
        XCTAssertNotNil(hidden.index(of: "out:pc:/x/raport.pdf"))
    }

    func testGroupSyncFolderHangsOnGroup() throws {
        let group = NetworkGraph.GroupInfo(id: "g1", name: "Biuro", memberIDs: ["pc"])
        let info = NetworkGraph.SyncFolderInfo(deviceID: "group:g1", name: "Biuro", root: root.appending(path: "Biuro"),
                                               files: [.init(path: "plan.txt", size: 10), .init(path: "Dokumenty/a.pdf", size: 5)],
                                               groupID: "g1")
        let graph = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [info], history: [], groups: [group])
        let folder = try XCTUnwrap(graph.index(of: "sync:group-g1"))
        XCTAssertEqual(graph.parent(of: folder), graph.index(of: "group:g1"))
        XCTAssertEqual(graph.nodes[folder].groupID, "g1")
        XCTAssertNotNil(graph.index(of: "syncf:group-g1:plan.txt"))
        XCTAssertNotNil(graph.index(of: "sync:group-g1/Dokumenty"))
        let hidden = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [info], history: [], groups: [group], showGroups: false)
        XCTAssertNil(hidden.index(of: "sync:group-g1"))
    }

    func testTogglesAndLimits() {
        let many = (0..<500).map { NetworkGraph.SyncFile(path: "f\($0).txt", size: 1) }
        let history = (0..<60).map { entry("pc", incoming: true, ["/d/\($0).txt"], minutes: Double($0)) }
        let full = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root, files: many)], history: history)
        XCTAssertEqual(full.nodes.filter { $0.kind == .syncFile }.count, NetworkGraph.syncFileLimit)
        let received = full.nodes.filter { $0.kind == .received }
        XCTAssertEqual(received.count, NetworkGraph.historyPerDevice)
        XCTAssertEqual(received.first?.label, "59.txt", "Najnowsze pierwsze")
        let bare = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root, files: many)], history: history,
                                      showSync: false, showHistory: false)
        XCTAssertEqual(bare.nodes.count, 3)
        let noSync = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "nie-ma", name: "X", root: root, files: many)], history: [])
        XCTAssertNil(noSync.index(of: "sync:nie-ma"))
    }

    func testLayoutSettlesAndKeepsPositions() {
        let files = (0..<40).map { NetworkGraph.SyncFile(path: "f\($0).txt", size: 100) }
        let graph = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root, files: files)], history: [])
        var layout = ForceLayout()
        layout.update(graph)
        layout.settle(steps: 2000)
        XCTAssertFalse(layout.isMoving)
        XCTAssertEqual(layout.positions[0], .zero)
        XCTAssertFalse(layout.positions.contains { !$0.x.isFinite || !$0.y.isFinite || !$0.z.isFinite })
        // Pliki blisko swojego folderu, komputery dalej od środka niż pliki od folderu.
        let folder = layout.position(of: "sync:pc")!, file = layout.position(of: "syncf:pc:f3.txt")!, pc = layout.position(of: "dev:pc")!
        XCTAssertLessThan(simd_distance(folder, file), simd_distance(.zero, pc))
        // Ten sam graf z jednym plikiem więcej: znane kulki zostają tam, gdzie były.
        let more = NetworkGraph.build(meName: "Mac", devices: devices(), syncFolders: [.init(deviceID: "pc", name: "PC", root: root,
                                                                     files: files + [NetworkGraph.SyncFile(path: "nowy.txt", size: 1)])], history: [])
        layout.update(more)
        XCTAssertEqual(layout.position(of: "dev:pc"), pc)
        XCTAssertNotNil(layout.position(of: "syncf:pc:nowy.txt"))
    }
}
