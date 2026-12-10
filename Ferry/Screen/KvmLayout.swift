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
}
