import SwiftUI

/// Okno „Układ ekranów” dla wspólnej myszy.
enum LayoutWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(model: FerryModel, device: DeviceItem) {
        window?.close()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.title = String(localized: "Układ ekranów — \(device.name)")
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: LayoutView(device: device, close: { window.close() }).environment(model))
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

/// Drugi komputer przeciągany i przyklejany do wolnej krawędzi monitora; kursor przejdzie tylko przez wspólny fragment.
struct LayoutView: View {
    @Environment(FerryModel.self) private var model
    let device: DeviceItem
    let close: () -> Void

    @State private var monitors = FerryModel.monitorBoxes
    @State private var layout: KvmLayout?
    /// Monitory drugiego komputera w tych samych współrzędnych co `monitors` (przesuwane razem). Starsza wersja — jeden prostokąt.
    @State private var screens: [RemoteScreen] = []
    @State private var dragOffset: CGSize = .zero
    /// Pozostałe komputery wspólnej myszy — szare, nie można na nie nachodzić.
    @State private var others: [Box] = []

    struct RemoteScreen: Equatable {
        var id: Int?
        var box: Box
        var main: Bool
    }

    private let board = CGSize(width: 670, height: 360)
    private var mainBox: Box { Box(CGDisplayBounds(CGMainDisplayID())) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Układ ekranów").font(.title2.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                Text("Przeciągnij drugi komputer tam, gdzie stoi względem monitorów. Kursor przejdzie tylko przez wspólny fragment krawędzi.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            if let layout {
                canvas(layout)
                    .frame(width: board.width, height: board.height)
                    .panel(padding: 0)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            }
            HStack {
                Text(hint).font(.caption).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cała krawędź pulpitu") {
                    model.saveKvmLayout(nil, for: device.id)
                    close()
                }
                .help(Text("Bez układu — jak w starszych wersjach"))
                Button("Zapisz") {
                    model.saveKvmLayout(layout, for: device.id)
                    close()
                }
                .buttonStyle(.glow)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.top, 34)
        .padding(.bottom, 20)
        .frame(width: 720)
        .background(AuroraBackground())
        .tint(Theme.Colors.accent)
        .task { await load() }
    }

    private func load() async {
        // Na start: zapisany układ albo drugi komputer (16:10, wysokość głównego) przy krawędzi pulpitu.
        let main = mainBox
        let current = model.currentKvmLayout(for: device.id)
        let start = model.hasCustomKvmLayout(for: device.id) ? current : place(w: main.h * 16 / 10, h: main.h, edge: current.edge)
        layout = start
        others = model.otherSharedRemotes(than: device.id)
        screens = [RemoteScreen(id: start.display, box: start.remote, main: true)]
        guard let displays = await model.remoteDisplays(of: device), let remoteMain = displays.first(where: \.main) ?? displays.first else { return }
        // Wszystkie monitory drugiego komputera w prawdziwym ułożeniu (od 1.8.7); skala: jego główny = wysokość naszego głównego.
        let anchor = start.display.flatMap { id in displays.first { $0.id == id } }
        let mainHeight = if let anchor, let af = anchor.frame, let mf = remoteMain.frame, af.h > 0 {
            Int((Double(start.remote.h) * Double(mf.h) / Double(af.h)).rounded())
        } else { main.h }
        if let group = KvmLayout.group(of: displays, mainHeight: mainHeight, anchor: anchor?.id, x: start.remote.x, y: start.remote.y),
           let snapped = KvmLayout.snapGroup(monitors, group) {
            layout = snapped.layout
            screens = zip(group, displays).map { item, info in
                RemoteScreen(id: item.id, box: Box(item.box.x + snapped.dx, item.box.y + snapped.dy, item.box.w, item.box.h), main: info.main)
            }
        } else if remoteMain.width > 0, remoteMain.height > 0, var current = layout {
            // Starsza wersja bez położeń: jeden prostokąt w proporcjach głównego ekranu.
            current.remote.w = Int((Double(current.remote.h) * Double(remoteMain.width) / Double(remoteMain.height)).rounded())
            if let resized = KvmLayout.snap(monitors, current.remote) {
                layout = resized
                screens = [RemoteScreen(id: nil, box: resized.remote, main: true)]
            }
        }
    }

    private func place(w: Int, h: Int, edge: ScreenEdge) -> KvmLayout {
        let left = monitors.map(\.x).min() ?? 0, top = monitors.map(\.y).min() ?? 0
        let right = monitors.map(\.right).max() ?? 0, bottom = monitors.map(\.bottom).max() ?? 0
        let main = mainBox
        let box = switch edge {
        case .left: Box(left - w, main.y, w, h)
        case .top: Box(main.x, top - h, w, h)
        case .bottom: Box(main.x, bottom, w, h)
        case .right: Box(right, main.y, w, h)
        }
        return KvmLayout.snap(monitors, box) ?? KvmLayout.whole(main, edge: .right)
    }

    /// Skala i przesunięcie: wszystko (z zapasem na przeciąganie) mieści się na planszy.
    private func transform(_ layout: KvmLayout) -> (scale: CGFloat, dx: CGFloat, dy: CGFloat) {
        let all = monitors + [layout.remote] + screens.map(\.box) + others
        let left = all.map(\.x).min()!, top = all.map(\.y).min()!, right = all.map(\.right).max()!, bottom = all.map(\.bottom).max()!
        let margin = CGFloat(max(layout.remote.w, layout.remote.h)) * 0.35
        let scale = min(board.width / (CGFloat(right - left) + 2 * margin), board.height / (CGFloat(bottom - top) + 2 * margin))
        let dx = (board.width - CGFloat(right - left) * scale) / 2 - CGFloat(left) * scale
        let dy = (board.height - CGFloat(bottom - top) * scale) / 2 - CGFloat(top) * scale
        return (scale, dx, dy)
    }

    private func rect(_ box: Box, _ t: (scale: CGFloat, dx: CGFloat, dy: CGFloat)) -> CGRect {
        CGRect(x: t.dx + CGFloat(box.x) * t.scale, y: t.dy + CGFloat(box.y) * t.scale, width: CGFloat(box.w) * t.scale,
               height: CGFloat(box.h) * t.scale).insetBy(dx: 2, dy: 2)
    }

    @ViewBuilder
    private func canvas(_ layout: KvmLayout) -> some View {
        let t = transform(layout)
        let main = mainBox
        let ordered = monitors.sorted { a, b in a == main ? true : b == main ? false : a.x < b.x }
        ZStack(alignment: .topLeading) {
            ForEach(Array(ordered.enumerated()), id: \.element) { index, monitor in
                let r = rect(monitor, t)
                VStack(spacing: 2) {
                    Text(verbatim: "\(index + 1)").font(.title3.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text(monitor == main ? "Główny" : "Monitor").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    Text(verbatim: "\(monitor.w)×\(monitor.h)").font(.caption2).foregroundStyle(Theme.Colors.textSecondary.opacity(0.7))
                }
                .frame(width: r.width, height: r.height)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.Colors.elevated))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.Colors.border))
                .offset(x: r.minX, y: r.minY)
            }
            ForEach(Array(others.enumerated()), id: \.offset) { _, box in
                let r = rect(box, t)
                Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(Theme.Colors.textSecondary)
                    .frame(width: r.width, height: r.height)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.Colors.elevated.opacity(0.6)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.Colors.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .offset(x: r.minX, y: r.minY)
                    .help(Text("Inny komputer wspólnej myszy"))
            }
            ForEach(Array(screens.enumerated()), id: \.offset) { _, screen in
                let r = rect(screen.box, t)
                let touching = screen.box == layout.remote
                VStack(spacing: 4) {
                    if screen.main {
                        Image(systemName: device.symbol).font(.title2).foregroundStyle(Theme.accentGradient)
                        Text(device.name).font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary).multilineTextAlignment(.center)
                    }
                    if screens.count > 1 {
                        Text(screen.main ? String(localized: "Główny") : String(localized: "Ekran \((screen.id ?? 0) + 1)"))
                            .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                .padding(6)
                .frame(width: r.width, height: r.height)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.Colors.accent.opacity(touching ? 0.26 : 0.14)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.Colors.accent.opacity(touching ? 1 : 0.6), lineWidth: 1.5))
                .offset(x: r.minX + dragOffset.width, y: r.minY + dragOffset.height)
                .gesture(DragGesture()
                    .onChanged { dragOffset = $0.translation }
                    .onEnded { value in
                        // Cała grupa z powrotem na współrzędne pulpitu i przyklejenie do najbliższej wolnej krawędzi.
                        let dx = Int((value.translation.width / t.scale).rounded()), dy = Int((value.translation.height / t.scale).rounded())
                        dragOffset = .zero
                        let moved = screens.map { (id: $0.id, box: Box($0.box.x + dx, $0.box.y + dy, $0.box.w, $0.box.h)) }
                        if let snapped = KvmLayout.snapGroup(monitors, moved),
                           !moved.contains(where: { item in
                               let box = Box(item.box.x + snapped.dx, item.box.y + snapped.dy, item.box.w, item.box.h)
                               return others.contains { $0.overlaps(box) }
                           }) {
                            self.layout = snapped.layout
                            screens = zip(moved, screens).map { item, old in
                                RemoteScreen(id: item.id, box: Box(item.box.x + snapped.dx, item.box.y + snapped.dy, item.box.w, item.box.h), main: old.main)
                            }
                        }
                    })
                .onHover { inside in if inside { NSCursor.openHand.push() } else { NSCursor.pop() } }
            }
            segmentLine(layout, t)
        }
        .animation(Theme.spring, value: layout)
        .animation(Theme.spring, value: screens)
    }

    /// Wspólny odcinek krawędzi — tędy przejdzie kursor.
    private func segmentLine(_ layout: KvmLayout, _ t: (scale: CGFloat, dx: CGFloat, dy: CGFloat)) -> some View {
        let (start, end) = layout.segment
        let m = layout.monitor
        let (a, b): (CGPoint, CGPoint) = switch layout.edge {
        case .right: (CGPoint(x: m.right, y: start), CGPoint(x: m.right, y: end))
        case .left: (CGPoint(x: m.x, y: start), CGPoint(x: m.x, y: end))
        case .top: (CGPoint(x: start, y: m.y), CGPoint(x: end, y: m.y))
        case .bottom: (CGPoint(x: start, y: m.bottom), CGPoint(x: end, y: m.bottom))
        }
        return Path { path in
            path.move(to: CGPoint(x: t.dx + a.x * t.scale, y: t.dy + a.y * t.scale))
            path.addLine(to: CGPoint(x: t.dx + b.x * t.scale, y: t.dy + b.y * t.scale))
        }
        .stroke(Theme.Colors.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
        .allowsHitTesting(false)
    }

    private var hint: String {
        guard let layout else { return "" }
        let (start, end) = layout.segment
        let side = switch layout.edge {
        case .left: String(localized: "po lewej")
        case .right: String(localized: "po prawej")
        case .top: String(localized: "nad")
        case .bottom: String(localized: "pod")
        }
        let target = layout.monitor == mainBox ? String(localized: "ekranu głównego") : String(localized: "tego monitora")
        return String(localized: "\(device.name) \(side) \(target) · wspólny fragment: \(end - start) pt")
    }
}
