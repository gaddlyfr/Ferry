import Foundation

/// Prostokąt we współrzędnych pulpitu (wszystkie monitory razem, z lewego górnego rogu ekranu głównego — jak CGDisplayBounds).
struct Box: Equatable, Hashable, Sendable, Codable {
    var x: Int
    var y: Int
    var w: Int
    var h: Int

    var right: Int { x + w }
    var bottom: Int { y + h }

    func overlaps(_ o: Box) -> Bool { x < o.right && o.x < right && y < o.bottom && o.y < bottom }

    init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    init(_ rect: CGRect) {
        self.init(Int(rect.minX.rounded()), Int(rect.minY.rounded()), Int(rect.width.rounded()), Int(rect.height.rounded()))
    }
}

/// Wspólna mysz z układem ekranów: drugi komputer (`remote`) przyłożony do krawędzi `edge` jednego monitora (`monitor`).
/// Kursor przechodzi tylko przez wspólny odcinek tych krawędzi. Geometria 1:1 z `KvmLayout.cs`.
struct KvmLayout: Equatable, Sendable, Codable {
    var monitor: Box
    var edge: ScreenEdge
    var remote: Box
    /// Ekran drugiego komputera (id z `displays`), którego krawędź styka się z `monitor` — `remote` to jego prostokąt.
    /// nil = drugi komputer jako jeden prostokąt (starsza wersja albo nieznane ekrany).
    var display: Int? = nil

    /// Najmniejszy wspólny odcinek krawędzi, żeby dało się przez niego przejechać.
    static let minOverlap = 40

    /// Stary sposób (cały pulpit, jedna krawędź): drugi komputer tej samej wielkości wzdłuż krawędzi.
    static func whole(_ desktop: Box, edge: ScreenEdge) -> KvmLayout {
        var remote = desktop
        switch edge {
        case .right: remote.x = desktop.right
        case .left: remote.x = desktop.x - desktop.w
        case .top: remote.y = desktop.y - desktop.h
        case .bottom: remote.y = desktop.bottom
        }
        return KvmLayout(monitor: desktop, edge: edge, remote: remote)
    }

    private var vertical: Bool { edge == .left || edge == .right }

    /// Wspólny odcinek krawędzi monitora i drugiego komputera [start, end) w osi wzdłuż krawędzi.
    var segment: (start: Int, end: Int) {
        vertical ? (max(monitor.y, remote.y), min(monitor.bottom, remote.bottom))
                 : (max(monitor.x, remote.x), min(monitor.right, remote.right))
    }

    /// Kursor w punkcie dotknął krawędzi we wspólnym odcinku → pozycja 0…1 wzdłuż krawędzi drugiego komputera.
    func exit(x: Int, y: Int) -> Double? {
        let (start, end) = segment
        let atEdge = switch edge {
        case .right: x >= monitor.right - 1 && y >= monitor.y && y < monitor.bottom
        case .left: x <= monitor.x && y >= monitor.y && y < monitor.bottom
        case .top: y <= monitor.y && x >= monitor.x && x < monitor.right
        case .bottom: y >= monitor.bottom - 1 && x >= monitor.x && x < monitor.right
        }
        guard atEdge else { return nil }
        let along = vertical ? y : x
        guard along >= start, along < end else { return nil }
        return vertical ? Double(along - remote.y) / Double(remote.h) : Double(along - remote.x) / Double(remote.w)
    }

    /// Kursor wraca z drugiego komputera w pozycji 0…1 → punkt przy krawędzi (odsunięty o `inset`), w obrębie wspólnego odcinka.
    func entry(position: Double, inset: Int) -> (x: Int, y: Int) {
        let (start, end) = segment
        let p = min(max(position, 0), 1)
        var along = vertical ? remote.y + Int(p * Double(remote.h)) : remote.x + Int(p * Double(remote.w))
        along = min(max(along, start), max(start, end - 1))
        return switch edge {
        case .right: (monitor.right - 1 - inset, along)
        case .left: (monitor.x + inset, along)
        case .top: (along, monitor.y + inset)
        case .bottom: (along, monitor.bottom - 1 - inset)
        }
    }

    /// Przykłada prostokąt drugiego komputera do najbliższej wolnej krawędzi któregoś monitora (jak w ustawieniach ekranów).
    /// Nie może nachodzić na żaden monitor i musi mieć z krawędzią co najmniej `minOverlap` wspólnego.
    static func snap(_ monitors: [Box], _ remote: Box) -> KvmLayout? {
        var best: KvmLayout?
        var bestDistance = Double.greatestFiniteMagnitude
        for m in monitors {
            for edge in [ScreenEdge.left, .right, .top, .bottom] {
                var candidate = remote
                if edge == .left || edge == .right {
                    let lo = m.y - remote.h + minOverlap, hi = m.bottom - minOverlap
                    guard lo <= hi else { continue }
                    candidate.x = edge == .right ? m.right : m.x - remote.w
                    candidate.y = min(max(remote.y, lo), hi)
                } else {
                    let lo = m.x - remote.w + minOverlap, hi = m.right - minOverlap
                    guard lo <= hi else { continue }
                    candidate.y = edge == .bottom ? m.bottom : m.y - remote.h
                    candidate.x = min(max(remote.x, lo), hi)
                }
                if monitors.contains(where: { $0.overlaps(candidate) }) { continue }
                let dx = Double(candidate.x - remote.x), dy = Double(candidate.y - remote.y)
                let distance = dx * dx + dy * dy
                if distance < bestDistance {
                    bestDistance = distance
                    best = KvmLayout(monitor: m, edge: edge, remote: candidate)
                }
            }
        }
        return best
    }

    /// Monitory drugiego komputera (id + prostokąt w tych samych współrzędnych co `monitors`) przesuwane razem.
    /// Wybiera najbliższe położenie, w którym któryś z nich przylega do wolnej krawędzi któregoś monitora, a żaden
    /// nie nachodzi na monitory. Zwraca układ (z `display` = przylegający ekran) i przesunięcie całej grupy.
    static func snapGroup(_ monitors: [Box], _ group: [(id: Int?, box: Box)]) -> (layout: KvmLayout, dx: Int, dy: Int)? {
        var best: (layout: KvmLayout, dx: Int, dy: Int)?
        var bestDistance = Double.greatestFiniteMagnitude
        for (id, box) in group {
            for m in monitors {
                for edge in [ScreenEdge.left, .right, .top, .bottom] {
                    var candidate = box
                    if edge == .left || edge == .right {
                        let lo = m.y - box.h + minOverlap, hi = m.bottom - minOverlap
                        guard lo <= hi else { continue }
                        candidate.x = edge == .right ? m.right : m.x - box.w
                        candidate.y = min(max(box.y, lo), hi)
                    } else {
                        let lo = m.x - box.w + minOverlap, hi = m.right - minOverlap
                        guard lo <= hi else { continue }
                        candidate.y = edge == .bottom ? m.bottom : m.y - box.h
                        candidate.x = min(max(box.x, lo), hi)
                    }
                    let dx = candidate.x - box.x, dy = candidate.y - box.y
                    let moved = group.map { Box($0.box.x + dx, $0.box.y + dy, $0.box.w, $0.box.h) }
                    if moved.contains(where: { r in monitors.contains { $0.overlaps(r) } }) { continue }
                    let distance = Double(dx * dx + dy * dy)
                    if distance < bestDistance {
                        bestDistance = distance
                        best = (KvmLayout(monitor: m, edge: edge, remote: candidate, display: id), dx, dy)
                    }
                }
            }
        }
        return best
    }

    /// Monitory drugiego komputera w skali tego (wysokość głównego ekranu drugiego = `mainHeight`), ustawione tak,
    /// że ekran `anchor` zaczyna się w punkcie (`x`, `y`). Bez położeń (starsza wersja) — nil.
    static func group(of displays: [DisplayInfo], mainHeight: Int, anchor: Int?, x: Int, y: Int) -> [(id: Int?, box: Box)]? {
        let framed = displays.compactMap { d in d.frame.map { (d.id, d.main, $0) } }
        guard !framed.isEmpty, framed.count == displays.count,
              let main = framed.first(where: { $0.1 }) ?? framed.first, main.2.h > 0 else { return nil }
        let scale = Double(mainHeight) / Double(main.2.h)
        let origin = framed.first(where: { $0.0 == anchor })?.2 ?? main.2
        return framed.map { id, _, f in
            (id, Box(x + Int((Double(f.x - origin.x) * scale).rounded()), y + Int((Double(f.y - origin.y) * scale).rounded()),
                     max(1, Int((Double(f.w) * scale).rounded())), max(1, Int((Double(f.h) * scale).rounded()))))
        }
    }
}

/// Ochrona przed przypadkowym przejściem kursora (wspólna mysz): martwe rogi i „dociśnięcie” do krawędzi.
/// Wołane przy każdym ruchu myszy przy krawędzi — tylko proste rachunki.
struct EdgeGate: Equatable, Sendable {
    /// Jak długo trzeba „dociskać” kursor do krawędzi, zanim przejdzie (0 = od razu).
    var delay: TimeInterval = 0
    /// Bez przejścia tak blisko rogu monitora (aktywne narożniki, przyciski okna, pasek przewijania przy rogu).
    var cornerMargin = 0
    private var touchedAt: Date?
    private var lastTouch: Date?

    /// Przerwa w dociskaniu dłuższa niż ta zaczyna odliczanie od nowa.
    static let pause: TimeInterval = 0.25
    /// Wielkość martwego rogu, gdy włączone.
    static let corner = 30

    init(delay: TimeInterval = 0, cornerMargin: Int = 0) {
        self.delay = delay
        self.cornerMargin = cornerMargin
    }

    /// Kursor w punkcie (`x`, `y`) dotyka krawędzi układu (`layout.exit` ≠ nil) — czy już może przejść.
    mutating func allows(_ layout: KvmLayout, x: Int, y: Int, now: Date = Date()) -> Bool {
        if cornerMargin > 0 {
            let vertical = layout.edge == .left || layout.edge == .right
            let along = vertical ? y : x
            let (start, end) = vertical ? (layout.monitor.y, layout.monitor.bottom) : (layout.monitor.x, layout.monitor.right)
            if along < start + cornerMargin || along >= end - cornerMargin {
                reset()
                return false
            }
        }
        guard delay > 0 else { return true }
        if let last = lastTouch, now.timeIntervalSince(last) > Self.pause { touchedAt = nil }
        lastTouch = now
        guard let touchedAt else {
            self.touchedAt = now
            return false
        }
        guard now.timeIntervalSince(touchedAt) >= delay else { return false }
        reset()
        return true
    }

    /// Kursor odjechał od krawędzi.
    mutating func reset() {
        touchedAt = nil
        lastTouch = nil
    }
}
