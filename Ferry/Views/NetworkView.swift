import AppKit
import SceneKit
import SwiftUI

/// Kolory kulek: ten Mac świeci jak słońce, każdy komputer ma swój kolor, a jego pliki ten sam
/// (odebrane — pełny, wysłane — jaśniejszy, we wspólnym folderze — lekko rozjaśniony).
enum GraphPalette {
    static let me = 0xFFE7A8
    /// Klucz własnego koloru tego Maca w zapisanych kolorach.
    static let meKey = "me"
    static let other = 0x8E8E93
    static let folder = 0x5BC0EB
    static let group = 0xC4B5FD
    static let packet = 0xFFF1C4
    static let devices = [0x3A8DFF, 0xB061FF, 0xFF8A2A, 0x4FE08A, 0xFF5FA2, 0x3FE0E0, 0xFFC94A, 0xA3E635]

    static func device(_ slot: Int) -> Int { devices[slot % devices.count] }

    /// Kolor komputera: wybrany przez użytkownika albo z palety wg kolejności.
    static func deviceHex(_ deviceID: String?, in graph: NetworkGraph) -> Int? {
        guard let deviceID else { return nil }
        return graph.customColors[deviceID] ?? graph.colorSlot(of: deviceID).map(device)
    }

    /// Zapis w ustawieniach: JSON {id: 0xRRGGBB}.
    static func decode(_ json: String) -> [String: Int] {
        (try? JSONDecoder().decode([String: Int].self, from: Data(json.utf8))) ?? [:]
    }

    static func encode(_ colors: [String: Int]) -> String {
        (try? String(decoding: JSONEncoder().encode(colors), as: UTF8.self)) ?? "{}"
    }

    static func hex(of color: Color) -> Int {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        let r = Int((ns.redComponent * 255).rounded()), g = Int((ns.greenComponent * 255).rounded()), b = Int((ns.blueComponent * 255).rounded())
        return (max(0, min(255, r)) << 16) | (max(0, min(255, g)) << 8) | max(0, min(255, b))
    }

    static let offlineGray = 0x5C5F70

    static func hex(for node: GraphNode, in graph: NetworkGraph) -> Int {
        let color = liveHex(for: node, in: graph)
        // Poza siecią: szary z odrobiną koloru komputera (widać, czyje to pliki).
        return graph.isOffline(node.deviceID) ? mix(color, offlineGray, 0.78) : color
    }

    static func mix(_ a: Int, _ b: Int, _ amount: Double) -> Int {
        let channel = { (shift: Int) -> Int in
            let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
            return Int((x + (y - x) * amount).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }

    private static func liveHex(for node: GraphNode, in graph: NetworkGraph) -> Int {
        let base = deviceHex(node.deviceID, in: graph) ?? other
        // Przesyłki w grupie: kolor grupy (wysłane jaśniejsze).
        if node.groupID != nil, node.isFile {
            return node.kind == .sent ? lighter(group, 0.35) : group
        }
        switch node.kind {
        case .me: return graph.customColors[meKey] ?? me
        case .folder: return folder
        case .group: return group
        case .device, .received: return base
        case .sent: return lighter(base, 0.4)
        case .syncFile: return lighter(base, 0.18)
        }
    }

    static func lighter(_ hex: Int, _ amount: Double) -> Int {
        let channel = { (shift: Int) -> Int in
            let value = Double((hex >> shift) & 0xFF)
            return Int((value + (255 - value) * amount).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }
}

extension NSColor {
    convenience init(hex: Int, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

struct NetworkView: View {
    @Environment(FerryModel.self) private var model
    @State private var syncFolders: [NetworkGraph.SyncFolderInfo] = []
    @State private var selectedID: String?
    @AppStorage("graphShowSync") private var showSync = true
    @AppStorage("graphShowHistory") private var showHistory = true
    @AppStorage("graphShowGroups") private var showGroups = true
    @AppStorage("graphSpin") private var spinning = true
    @AppStorage("graphDeviceColors") private var colorsJSON = "{}"
    @AppStorage("graphColorSlots") private var slotsJSON = "{}"

    private var graph: NetworkGraph {
        let _ = model.historyVersion
        let groups = model.groups.map { group in
            NetworkGraph.GroupInfo(id: group.id, name: group.name,
                                   memberIDs: model.members(of: group).filter { !$0.isMe }.map(\.id), locked: group.locked)
        }
        return NetworkGraph.build(meName: model.deviceName, devices: model.devices, syncFolders: syncFolders, history: model.history.all,
                                  groups: groups, showSync: showSync, showHistory: showHistory, showGroups: showGroups,
                                  customColors: GraphPalette.decode(colorsJSON),
                                  colorSlots: GraphPalette.decode(slotsJSON))
    }

    /// Urządzenia, z którymi coś się teraz przesyła (true = do nas) — po ich połączeniu lecą kulki.
    private var active: [String: Bool] {
        Dictionary(model.transfers.filter { $0.state == .running }.compactMap { transfer in transfer.peerID.map { ($0, transfer.incoming) } },
                   uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let graph = graph
        HStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                GraphSceneView(graph: graph, selected: selectedID, spinning: spinning, active: active) { selectedID = $0 }
                if graph.deviceCount == 0 {
                    Label("Brak sparowanych komputerów — sparuj komputer z menu Ferry w pasku.", systemImage: "info.circle")
                        .font(.callout)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.6)))
                        .padding(16)
                }
            }
            // Tylko pod pasek tytułu — nie pod pasek boczny okna (inaczej środek grafiki ucieka w lewo).
            .ignoresSafeArea(.container, edges: .top)
            Rectangle().fill(Theme.Colors.border).frame(width: 1).ignoresSafeArea(.container, edges: .top)
            sidebar(graph)
                .frame(width: 290)
                .background(Theme.Colors.surface)
        }
        .frame(minWidth: 760, minHeight: 480)
        .onChange(of: graph.colorSlots, initial: true) { _, slots in
            // Nowe przypisania kolorów zapamiętujemy, żeby zostały takie same.
            if slots != GraphPalette.decode(slotsJSON) { slotsJSON = GraphPalette.encode(slots) }
        }
        .task {
            // Listy plików folderów Ferry Sync (po jednym na komputer) — co 10 s, bez liczenia sum, w tle.
            while !Task.isCancelled {
                let folders = model.syncPeerIDs.map { ($0, model.syncFolderName(for: $0), model.syncFolder(for: $0), String?.none) }
                    + model.groups.filter { model.isGroupSyncing($0.id) }.compactMap { group in
                        model.groupSyncFolder(group.id).map { ("group:" + group.id, model.groupSyncFolderName(group), $0, Optional(group.id)) }
                    }
                syncFolders = await Task.detached(priority: .utility) {
                    folders.map { NetworkGraph.SyncFolderInfo(deviceID: $0.0, name: $0.1, root: $0.2.root, files: $0.2.list(), groupID: $0.3) }
                }.value
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func sidebar(_ graph: NetworkGraph) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                HStack(spacing: Theme.Spacing.m) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.title2)
                        .foregroundStyle(Theme.accentGradient)
                        .frame(width: 40, height: 40)
                        .background(RoundedRectangle(cornerRadius: 11).fill(Theme.Colors.accent.opacity(0.14)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sieć Ferry").font(.headline)
                        (Text("\(graph.deviceCount) urządzeń") + Text(verbatim: " · ") + Text("\(graph.fileCount) plików"))
                            .font(.caption)
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                .padding(.top, 28)

                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Wspólny folder", isOn: $showSync)
                    Toggle("Historia przesyłek", isOn: $showHistory)
                    Toggle("Grupy", isOn: $showGroups)
                    Toggle("Obrót", isOn: $spinning)
                }
                .toggleStyle(.trailingSwitch)
                .controlSize(.small)

                Divider()
                if let id = selectedID, let node = graph.nodes.first(where: { $0.id == id }) {
                    NodeDetail(node: node, hex: GraphPalette.hex(for: node, in: graph),
                               customColor: colorKey(node).flatMap { graph.customColors[$0] },
                               setColor: { setColor($0, for: colorKey(node)) }) { selectedID = nil }
                } else {
                    Text("Kliknij kulkę, żeby zobaczyć szczegóły. Przeciągnij, żeby obrócić; przewiń, żeby przybliżyć.")
                        .font(.callout)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                legend(graph)
            }
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.bottom, Theme.Spacing.l)
        }
    }

    /// Pod jakim kluczem zapisać kolor kulki: ten Mac albo id komputera (pliki i foldery — brak wyboru).
    private func colorKey(_ node: GraphNode) -> String? {
        switch node.kind {
        case .me: GraphPalette.meKey
        case .device: node.deviceID
        default: nil
        }
    }

    private func setColor(_ hex: Int?, for deviceID: String?) {
        guard let deviceID else { return }
        var colors = GraphPalette.decode(colorsJSON)
        colors[deviceID] = hex
        colorsJSON = GraphPalette.encode(colors)
    }

    private func legend(_ graph: NetworkGraph) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { selectedID = "me" } label: {
                LegendRow(hex: graph.customColors[GraphPalette.meKey] ?? GraphPalette.me) { Text("Ten Mac") }
            }
            .buttonStyle(.plain)
            .help(Text("Szczegóły i kolor komputera"))
            ForEach(graph.nodes.filter { if case .device = $0.kind { true } else { false } }) { node in
                // Klik w komputer w legendzie = jego szczegóły (tam też zmiana koloru).
                Button { selectedID = node.id } label: {
                    LegendRow(hex: GraphPalette.hex(for: node, in: graph)) { Text(verbatim: node.label) }
                }
                .buttonStyle(.plain)
                .help(Text("Szczegóły i kolor komputera"))
            }
            LegendRow(hex: GraphPalette.folder) { Text("Wspólny folder") }
            if graph.groupCount > 0 { LegendRow(hex: GraphPalette.group) { Text("Grupa") } }
            LegendRow(hex: GraphPalette.packet) { Text("Przesyłanie w toku") }
            LegendRow(hex: GraphPalette.offlineGray) { Text("Poza siecią (ostatnio znane pliki)") }
            Text("Pliki mają kolor swojego komputera: odebrane — pełny, wysłane — jaśniejszy.")
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .font(.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
    }
}

private struct LegendRow<Label: View>: View {
    let hex: Int
    @ViewBuilder let label: Label

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color(nsColor: NSColor(hex: hex)))
                .frame(width: 9, height: 9)
                .shadow(color: Color(nsColor: NSColor(hex: hex)).opacity(0.9), radius: 4)
            label.lineLimit(1)
        }
    }
}

/// Szczegóły klikniętej kulki i co można z nią zrobić.
private struct NodeDetail: View {
    @Environment(FerryModel.self) private var model
    let node: GraphNode
    let hex: Int
    var customColor: Int?
    var setColor: (Int?) -> Void = { _ in }
    let close: () -> Void

    private var device: DeviceItem? { node.deviceID.flatMap { id in model.devices.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Circle().fill(Color(nsColor: NSColor(hex: hex))).frame(width: 12, height: 12).padding(.top, 4)
                    .shadow(color: Color(nsColor: NSColor(hex: hex)), radius: 5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.label).font(.headline).lineLimit(3)
                    Text(kindText).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                Button { close() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .help(Text("Odznacz"))
            }
            if case .folder(top: false) = node.kind {
                Text("Plików w środku: \(node.itemCount)").font(.caption)
            }
            if node.size > 0 {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: node.size, countStyle: .file)).font(.caption)
            }
            if let date = node.date {
                Text(date.formatted(.dateTime.day().month(.abbreviated).hour().minute())).font(.caption)
            }
            if let status = node.deviceID.flatMap({ model.peerStatus[$0] }), case .device = node.kind {
                Text(verbatim: status.summary).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            actions
        }
    }

    private var kindText: String {
        let name = device?.name ?? ""
        if let groupID = node.groupID, node.kind != .group(locked: true), node.kind != .group(locked: false) {
            let group = model.group(groupID)?.name ?? ""
            switch node.kind {
            case .received: return String(localized: "Odebrany w grupie „\(group)” od: \(name)")
            case .sent: return String(localized: "Wysłany do grupy „\(group)”")
            case .folder(top: true): return String(localized: "Wspólny folder grupy „\(group)”")
            case .folder: return String(localized: "Podfolder wspólnego folderu grupy")
            case .syncFile: return String(localized: "We wspólnym folderze grupy „\(group)”")
            default: break
            }
        }
        switch node.kind {
        case .me: return String(localized: "Ten Mac")
        case let .device(platform, online, paired):
            if platform.isEmpty { return String(localized: "Znany z historii przesyłek (nie jest już sparowany)") }
            let system = platform == "windows" ? "Windows" : platform == "mac" ? "Mac" : platform
            if !paired { return String(localized: "\(system) · niesparowany") }
            if device?.peerQuit == true { return String(localized: "\(system) · Ferry wyłączony") }
            if device?.pausedByPeer == true { return String(localized: "\(system) · rozłączył ten Mac") }
            if device?.disconnected == true { return String(localized: "\(system) · rozłączony") }
            return online ? String(localized: "\(system) · w sieci") : String(localized: "\(system) · poza siecią")
        case .folder(top: true): return String(localized: "Wspólny folder z: \(name)")
        case .folder: return String(localized: "Podfolder wspólnego folderu")
        case .syncFile: return String(localized: "We wspólnym folderze z: \(name)")
        case .received: return String(localized: "Odebrany od: \(name)")
        case let .group(locked):
            let count = String(localized: "Grupa · \(node.itemCount) w grupie")
            return locked ? count + " · " + String(localized: "zablokowana") : count
        case .sent: return String(localized: "Wysłany do: \(name)")
        }
    }

    @ViewBuilder private var actions: some View {
        switch node.kind {
        case .syncFile, .received, .sent:
            if let url = node.url, FileManager.default.fileExists(atPath: url.path) {
                HStack {
                    Button("Otwórz") { NSWorkspace.shared.open(url) }
                    Button("Pokaż w Finderze") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            } else {
                Text("Tego pliku nie ma już w tym miejscu na dysku.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
        case .folder:
            if let url = node.url {
                Button("Otwórz folder") {
                    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(url)
                }
            }
        case .device:
            colorChooser
            if let device, device.paired, device.disconnected {
                Button("Połącz", systemImage: "play.circle") { model.connect(device) }
            } else if let device, device.paired {
                VStack(alignment: .leading, spacing: 6) {
                    Button("Rozłącz (bez zapominania)", systemImage: "pause.circle") { model.disconnect(device) }
                    Button("Wyślij pliki…", systemImage: "paperplane") { choose(for: device) }
                    if device.online {
                        Button("Podgląd ekranu", systemImage: "display") { model.openScreen(of: device, control: false) }
                        Button("Steruj", systemImage: "cursorarrow.motionlines") { model.openScreen(of: device, control: true) }
                    }
                }
            }
        case .me:
            colorChooser
            Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
        case .group:
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.streamers(in: String(node.id.dropFirst("group:".count)))) { device in
                    Button("Oglądaj: \(device.name)", systemImage: "play.rectangle") { model.watchStream(of: device) }
                        .buttonStyle(.borderedProminent)
                }
                if let group = model.group(String(node.id.dropFirst("group:".count))) {
                    Button("Wyślij pliki do grupy…", systemImage: "paperplane") { chooseForGroup(group) }
                }
                Button("Pokaż w Grupach", systemImage: "person.3") { MainNavigation.shared.section = .groups }
            }
        }
    }

    /// Kolor komputera (i jego plików): gotowe kolory, własny i powrót do domyślnego.
    private var colorChooser: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Kolor").font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
            HStack(spacing: 6) {
                ForEach(node.kind == .me ? [GraphPalette.me] + GraphPalette.devices.prefix(7) : GraphPalette.devices, id: \.self) { option in
                    Button { setColor(option) } label: {
                        Circle()
                            .fill(Color(nsColor: NSColor(hex: option)))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(.white, lineWidth: option == hex ? 2 : 0))
                    }
                    .buttonStyle(.plain)
                    .help(Text("Ustaw ten kolor"))
                }
                ColorPicker(selection: Binding(get: { Color(nsColor: NSColor(hex: hex)) },
                                               set: { setColor(GraphPalette.hex(of: $0)) }), supportsOpacity: false) { EmptyView() }
                    .labelsHidden()
                    .help(Text("Własny kolor"))
            }
            if customColor != nil {
                Button("Przywróć domyślny") { setColor(nil) }.buttonStyle(.accentLink).font(.caption)
            }
        }
    }

    private func chooseForGroup(_ group: FerryGroup) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Wyślij")
        if panel.runModal() == .OK, !panel.urls.isEmpty { model.sendFiles(panel.urls, toGroup: group) }
    }

    private func choose(for device: DeviceItem) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Wyślij")
        if panel.runModal() == .OK, !panel.urls.isEmpty { model.sendFiles(panel.urls, to: device) }
    }
}

/// Widok SceneKit z grafem.
struct GraphSceneView: NSViewRepresentable {
    let graph: NetworkGraph
    let selected: String?
    let spinning: Bool
    let active: [String: Bool]
    let onSelect: (String?) -> Void

    func makeCoordinator() -> GraphScene { GraphScene() }

    func makeNSView(context: Context) -> SCNView { context.coordinator.view }

    func updateNSView(_ view: SCNView, context: Context) {
        let scene = context.coordinator
        scene.onSelect = onSelect
        scene.spinning = spinning
        scene.active = active
        scene.show(graph)
        if scene.selected != selected { scene.selected = selected }
    }

    static func dismantleNSView(_ view: SCNView, coordinator: GraphScene) {
        coordinator.stop()
    }
}

/// Scena: kulki, linie połączeń (jedna geometria), kulki „przesyłania” i powolny obrót.
@MainActor
final class GraphScene: NSObject {
    let view = SCNView()
    private let scene = SCNScene()
    private let world = SCNNode()
    private let lines = SCNNode()
    private var layout = ForceLayout()
    private var graph = NetworkGraph()
    private var nodes: [String: SCNNode] = [:]
    private var packets: [SCNNode] = []
    private var spheres: [String: SCNSphere] = [:]
    private var timer: Timer?
    private var phase: Float = 0

    var spinning = true
    var active: [String: Bool] = [:]
    var onSelect: ((String?) -> Void)?
    var selected: String? {
        didSet { highlight() }
    }

    override init() {
        super.init()
        view.scene = scene
        view.backgroundColor = NSColor(hex: 0x01010F)
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 30
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zFar = 5000
        camera.camera?.fieldOfView = 50
        // Poświata jak od słońca: świecące kulki (emisja > 1) rozmywają się w blask, napisy i linie nie.
        camera.camera?.wantsHDR = true
        camera.camera?.wantsExposureAdaptation = false
        camera.camera?.bloomThreshold = 1.0
        camera.camera?.bloomIntensity = 0.8
        camera.camera?.bloomBlurRadius = 8
        camera.position = SCNVector3(0, 0, 230)
        let light = SCNNode()
        light.light = SCNLight()
        light.light?.type = .omni
        light.light?.intensity = 750
        camera.addChildNode(light)
        scene.rootNode.addChildNode(camera)
        view.pointOfView = camera
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 300
        scene.rootNode.addChildNode(ambient)
        scene.rootNode.addChildNode(world)
        world.addChildNode(lines)
        view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(click(_:))))
        let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func show(_ new: NetworkGraph) {
        guard new != graph else { return }
        let first = graph.nodes.isEmpty
        graph = new
        layout.update(new)
        if first { layout.settle(steps: 150) }
        let ids = Set(new.nodes.map(\.id))
        for (id, node) in nodes where !ids.contains(id) {
            node.removeFromParentNode()
            nodes[id] = nil
        }
        for item in new.nodes {
            let node = nodes[item.id] ?? {
                let node = SCNNode()
                node.name = item.id
                world.addChildNode(node)
                nodes[item.id] = node
                return node
            }()
            style(node, item)
        }
        applyPositions()
        rebuildLines()
        highlight()
    }

    private func radius(_ item: GraphNode) -> CGFloat {
        switch item.kind {
        case .me: 5.5
        case let .device(_, _, paired): paired ? 4.2 : 3.2
        case let .folder(top): top ? 3.2 : 1.5 + min(1.5, log10(Double(max(item.itemCount, 1))) * 0.8)
        case .syncFile: 0.75 + min(0.65, log10(Double(max(item.size, 1))) / 10)
        case .received, .sent: 0.95
        case .group: 3.6
        }
    }

    private func style(_ node: SCNNode, _ item: GraphNode) {
        let offline = graph.isOffline(item.deviceID)
        let alpha: CGFloat = offline ? 0.6 : 1
        let hex = GraphPalette.hex(for: item, in: graph)
        let liveGlow: CGFloat = switch item.kind {
        case .me: 1.6
        case .device: 1.25
        case .folder: 1.15
        case .group: 1.2
        default: 1.05
        }
        let glow = offline ? 0.55 : liveGlow
        node.geometry = sphere(radius: radius(item), hex: hex, alpha: alpha, glow: glow)
        node.childNodes.forEach { $0.removeFromParentNode() }
        // Korona w kolorze kulki (miękka tarcza zawsze zwrócona do kamery) — świeci jak słońce.
        let corona: CGFloat = item.kind == .me ? 3.0 : item.isFile ? 2.2 : 2.4
        node.addChildNode(halo(hex: hex, radius: radius(item) * corona, alpha: alpha))
        switch item.kind {
        case .me, .device, .folder(top: true), .group:
            node.addChildNode(label(item.label, above: radius(item)))
        default:
            break
        }
    }

    /// Geometrie współdzielone (ten sam rozmiar i kolor = jedna kula) — setki plików bez setek materiałów.
    private func sphere(radius: CGFloat, hex: Int, alpha: CGFloat, glow: CGFloat = 1.05) -> SCNSphere {
        let key = "\(Int(radius * 20))-\(hex)-\(Int(alpha * 100))-\(Int(glow * 10))"
        if let cached = spheres[key] { return cached }
        let sphere = SCNSphere(radius: radius)
        sphere.segmentCount = radius > 2 ? 32 : 14
        let material = SCNMaterial()
        // Kulka sama świeci (jak gwiazda), środek jaśniejszy od koloru.
        material.lightingModel = .constant
        material.diffuse.contents = NSColor.black
        material.emission.contents = NSColor(hex: hex)
        material.emission.intensity = glow
        material.transparency = alpha
        sphere.materials = [material]
        spheres[key] = sphere
        return sphere
    }

    private var haloImages: [Int: NSImage] = [:]

    private var haloPlanes: [String: SCNPlane] = [:]

    private func halo(hex: Int, radius: CGFloat, alpha: CGFloat) -> SCNNode {
        let key = "\(hex)-\(Int(radius * 10))-\(Int(alpha * 100))"
        if let plane = haloPlanes[key] { return haloNode(plane) }
        let image = haloImages[hex] ?? {
            let size = 128
            let image = NSImage(size: NSSize(width: size, height: size))
            image.lockFocus()
            let color = NSColor(hex: hex)
            // Promień gradientu = promień tarczy, więc na brzegu jest już całkiem przezroczysto (bez widocznej krawędzi).
            let center = NSPoint(x: size / 2, y: size / 2)
            NSGradient(colors: [color.withAlphaComponent(0.32), color.withAlphaComponent(0.1), color.withAlphaComponent(0.02), color.withAlphaComponent(0)],
                       atLocations: [0, 0.22, 0.55, 1], colorSpace: .sRGB)?
                .draw(fromCenter: center, radius: 0, toCenter: center, radius: CGFloat(size) / 2, options: [])
            image.unlockFocus()
            haloImages[hex] = image
            return image
        }()
        let plane = SCNPlane(width: radius * 2, height: radius * 2)
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = image
        material.blendMode = .add
        material.writesToDepthBuffer = false
        material.transparency = alpha
        plane.materials = [material]
        haloPlanes[key] = plane
        return haloNode(plane)
    }

    private func haloNode(_ plane: SCNPlane) -> SCNNode {
        let node = SCNNode(geometry: plane)
        node.constraints = [SCNBillboardConstraint()]
        node.categoryBitMask = 2
        node.renderingOrder = -1
        return node
    }

    private func label(_ text: String, above radius: CGFloat) -> SCNNode {
        let geometry = SCNText(string: String(text.prefix(40)), extrusionDepth: 0)
        geometry.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        geometry.flatness = 0.2
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor(white: 0.92, alpha: 0.9)
        // Napisy zawsze na wierzchu (nie chowają się za kulkami).
        material.readsFromDepthBuffer = false
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        let (low, high) = node.boundingBox
        node.pivot = SCNMatrix4MakeTranslation((high.x - low.x) / 2 + low.x, low.y, 0)
        node.scale = SCNVector3(0.32, 0.32, 0.32)
        node.position = SCNVector3(0, radius + 1.5, 0)
        node.constraints = [SCNBillboardConstraint()]
        node.categoryBitMask = 2 // etykiety nie łapią kliknięć
        node.renderingOrder = 10
        return node
    }

    private func applyPositions() {
        for (index, id) in layout.ids.enumerated() {
            nodes[id]?.simdPosition = layout.positions[index]
        }
    }

    private func rebuildLines() {
        guard !graph.links.isEmpty else {
            lines.geometry = nil
            return
        }
        let vertices = layout.positions.map { SCNVector3($0) }
        var indices: [UInt32] = []
        indices.reserveCapacity(graph.links.count * 2)
        for link in graph.links {
            indices.append(UInt32(link.a))
            indices.append(UInt32(link.b))
        }
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                                   elements: [SCNGeometryElement(indices: indices, primitiveType: .line)])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = NSColor(srgbRed: 0.66, green: 0.68, blue: 0.9, alpha: 1)
        material.transparency = 0.38
        material.writesToDepthBuffer = false
        geometry.materials = [material]
        lines.geometry = geometry
    }

    private func highlight() {
        for (id, node) in nodes {
            let scale: Float = id == selected ? 1.7 : 1
            node.simdScale = SIMD3(repeating: scale)
        }
    }

    private func tick() {
        // Okno zminimalizowane albo całkiem zasłonięte — nic nie liczymy (bateria).
        guard let window = view.window, window.occlusionState.contains(.visible) else { return }
        if layout.step() {
            layout.step() // dwa kroki na klatkę (30 kl./s) — układ ustala się tak szybko jak wcześniej
            applyPositions()
            rebuildLines()
        }
        if spinning { world.simdEulerAngles.y += 0.0024 } // 30 kl./s — oszczędniej dla baterii
        animatePackets()
    }

    /// Przesyłanie w toku: po trzy jasne kulki lecą wzdłuż połączenia (do tego Maca albo od niego).
    private func animatePackets() {
        phase += 0.02
        if phase >= 1 { phase -= 1 }
        var wanted: [SIMD3<Float>] = []
        for (deviceID, incoming) in active {
            guard let device = layout.position(of: "dev:" + deviceID) else { continue }
            for k in 0..<3 {
                let t = (phase + Float(k) / 3).truncatingRemainder(dividingBy: 1)
                wanted.append(incoming ? device + (SIMD3<Float>.zero - device) * t : device * t)
            }
        }
        while packets.count < wanted.count {
            let packet = SCNNode(geometry: sphere(radius: 1.1, hex: GraphPalette.packet, alpha: 1, glow: 1.8))
            packet.categoryBitMask = 2
            world.addChildNode(packet)
            packets.append(packet)
        }
        for (index, packet) in packets.enumerated() {
            packet.isHidden = index >= wanted.count
            if index < wanted.count { packet.simdPosition = wanted[index] }
        }
    }

    @objc private func click(_ recognizer: NSClickGestureRecognizer) {
        let point = recognizer.location(in: view)
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .categoryBitMask: 1])
        let id = hits.lazy.compactMap(\.node.name).first { self.nodes[$0] != nil }
        onSelect?(id)
    }
}
