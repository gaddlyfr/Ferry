import AppKit
import SceneKit
import SwiftUI

/// Okno „Ferry” (poza paskiem menu): sieć 3D — ten Mac, komputery i ich pliki. Gdy okno jest otwarte, Ferry ma ikonę w Docku.
enum NetworkWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(model: FerryModel) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.title = "Ferry"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.minSize = NSSize(width: 760, height: 480)
            window.center()
            window.setFrameAutosaveName("FerryNetwork")
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // Zamknięte okno nie liczy grafiki w tle; Ferry wraca tylko do paska menu.
                    NetworkWindow.window?.contentView = nil
                    NSApp.setActivationPolicy(.accessory)
                }
            }
            self.window = window
        }
        if window?.contentView == nil {
            window?.contentView = NSHostingView(rootView: AnyView(NetworkView().environment(model).preferredColorScheme(.dark)))
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Kolory kulek (jak w legendzie).
enum GraphPalette {
    static let me = 0xC9C0E6
    static let mac = 0x2A78B4
    static let windows = 0x6A3AA0
    static let other = 0x8E8E93
    static let folder = 0x5BC0EB
    static let syncFile = 0x93C46C
    static let received = 0xE27B1C
    static let sent = 0xD9A35C
    static let packet = 0xFFE29A

    static func hex(for node: GraphNode) -> Int {
        switch node.kind {
        case .me: me
        case let .device(platform, _, _): platform == "windows" ? windows : platform == "mac" ? mac : other
        case .folder: folder
        case .syncFile: syncFile
        case .received: received
        case .sent: sent
        }
    }
}

extension NSColor {
    convenience init(hex: Int, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

struct NetworkView: View {
    @Environment(FerryModel.self) private var model
    @State private var syncFiles: [NetworkGraph.SyncFile] = []
    @State private var selectedID: String?
    @AppStorage("graphShowSync") private var showSync = true
    @AppStorage("graphShowHistory") private var showHistory = true
    @AppStorage("graphSpin") private var spinning = true

    private var graph: NetworkGraph {
        let _ = model.historyVersion
        return NetworkGraph.build(meName: model.deviceName, devices: model.devices, syncPeerID: model.syncPeerID,
                                  syncRoot: model.syncFolder.root, syncFiles: syncFiles, history: model.history.all,
                                  showSync: showSync, showHistory: showHistory)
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
            .ignoresSafeArea()
            Rectangle().fill(Theme.Colors.border).frame(width: 1).ignoresSafeArea()
            sidebar(graph)
                .frame(width: 290)
                .background(Theme.Colors.surface)
        }
        .frame(minWidth: 760, minHeight: 480)
        .task {
            // Lista plików wspólnego folderu — co 10 s (bez liczenia sum, w tle).
            while !Task.isCancelled {
                let folder = model.syncFolder
                let enabled = model.syncPeerID != nil
                syncFiles = enabled ? await Task.detached(priority: .utility) { folder.list() }.value : []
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
                    Toggle("Obrót", isOn: $spinning)
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Divider()
                if let id = selectedID, let node = graph.nodes.first(where: { $0.id == id }) {
                    NodeDetail(node: node) { selectedID = nil }
                } else {
                    Text("Kliknij kulkę, żeby zobaczyć szczegóły. Przeciągnij, żeby obrócić; przewiń, żeby przybliżyć.")
                        .font(.callout)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                legend
            }
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.bottom, Theme.Spacing.l)
        }
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            LegendRow(hex: GraphPalette.me, text: "Ten Mac")
            LegendRow(hex: GraphPalette.mac, text: "Mac")
            LegendRow(hex: GraphPalette.windows, text: "Windows")
            LegendRow(hex: GraphPalette.folder, text: "Wspólny folder")
            LegendRow(hex: GraphPalette.syncFile, text: "Plik we wspólnym folderze")
            LegendRow(hex: GraphPalette.received, text: "Odebrany plik")
            LegendRow(hex: GraphPalette.sent, text: "Wysłany plik")
            LegendRow(hex: GraphPalette.packet, text: "Przesyłanie w toku")
        }
        .font(.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
    }
}

private struct LegendRow: View {
    let hex: Int
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(nsColor: NSColor(hex: hex))).frame(width: 9, height: 9)
            Text(text)
        }
    }
}

/// Szczegóły klikniętej kulki i co można z nią zrobić.
private struct NodeDetail: View {
    @Environment(FerryModel.self) private var model
    let node: GraphNode
    let close: () -> Void

    private var device: DeviceItem? { node.deviceID.flatMap { id in model.devices.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Circle().fill(Color(nsColor: NSColor(hex: GraphPalette.hex(for: node)))).frame(width: 12, height: 12).padding(.top, 4)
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
        switch node.kind {
        case .me: return String(localized: "Ten Mac")
        case let .device(platform, online, paired):
            let system = platform == "windows" ? "Windows" : platform == "mac" ? "Mac" : platform
            if !paired { return String(localized: "\(system) · niesparowany") }
            return online ? String(localized: "\(system) · w sieci") : String(localized: "\(system) · poza siecią")
        case .folder(top: true): return String(localized: "Wspólny folder z: \(name)")
        case .folder: return String(localized: "Podfolder wspólnego folderu")
        case .syncFile: return String(localized: "We wspólnym folderze z: \(name)")
        case .received: return String(localized: "Odebrany od: \(name)")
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
            if let device, device.paired {
                VStack(alignment: .leading, spacing: 6) {
                    Button("Wyślij pliki…", systemImage: "paperplane") { choose(for: device) }
                    if device.online {
                        Button("Podgląd ekranu", systemImage: "display") { model.openScreen(of: device, control: false) }
                        Button("Steruj", systemImage: "cursorarrow.motionlines") { model.openScreen(of: device, control: true) }
                    }
                }
            }
        case .me:
            Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
        }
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
        view.preferredFramesPerSecond = 60
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zFar = 5000
        camera.camera?.fieldOfView = 50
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
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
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
        case let .folder(top): top ? 3.2 : 2.0
        case .syncFile: 0.75 + min(0.65, log10(Double(max(item.size, 1))) / 10)
        case .received, .sent: 0.95
        }
    }

    private func style(_ node: SCNNode, _ item: GraphNode) {
        var alpha: CGFloat = 1
        if case let .device(_, online, _) = item.kind, !online { alpha = 0.35 }
        node.geometry = sphere(radius: radius(item), hex: GraphPalette.hex(for: item), alpha: alpha)
        node.childNodes.forEach { $0.removeFromParentNode() }
        switch item.kind {
        case .me, .device, .folder(top: true):
            node.addChildNode(label(item.label, above: radius(item)))
        default:
            break
        }
    }

    /// Geometrie współdzielone (ten sam rozmiar i kolor = jedna kula) — setki plików bez setek materiałów.
    private func sphere(radius: CGFloat, hex: Int, alpha: CGFloat) -> SCNSphere {
        let key = "\(Int(radius * 20))-\(hex)-\(Int(alpha * 100))"
        if let cached = spheres[key] { return cached }
        let sphere = SCNSphere(radius: radius)
        sphere.segmentCount = radius > 2 ? 32 : 14
        let material = SCNMaterial()
        material.lightingModel = .blinn
        material.diffuse.contents = NSColor(hex: hex)
        material.emission.contents = NSColor(hex: hex).blended(withFraction: 0.85, of: .black) ?? NSColor.black
        material.specular.contents = NSColor(white: 1, alpha: 0.35)
        material.transparency = alpha
        sphere.materials = [material]
        spheres[key] = sphere
        return sphere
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
        guard view.window != nil else { return }
        if layout.step() {
            applyPositions()
            rebuildLines()
        }
        if spinning { world.simdEulerAngles.y += 0.0012 }
        animatePackets()
    }

    /// Przesyłanie w toku: po trzy jasne kulki lecą wzdłuż połączenia (do tego Maca albo od niego).
    private func animatePackets() {
        phase += 0.01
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
            let packet = SCNNode(geometry: sphere(radius: 1.1, hex: GraphPalette.packet, alpha: 1))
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
