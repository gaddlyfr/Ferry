import Foundation
import simd

/// Układ 3D „na siłach” (jak w grafach notatek): kulki się odpychają, połączenia działają jak sprężyny.
/// Węzeł 0 (ten Mac) stoi w środku. Przy zmianie grafu znane kulki zostają na miejscu, nowe pojawiają się przy rodzicu.
struct ForceLayout {
    private(set) var ids: [String] = []
    private(set) var positions: [SIMD3<Float>] = []
    private var velocities: [SIMD3<Float>] = []
    private var links: [GraphLink] = []
    private var weights: [Float] = []
    /// „Temperatura”: maleje z każdym krokiem; poniżej `restAlpha` układ stoi.
    private(set) var alpha: Float = 1
    static let restAlpha: Float = 0.015

    var isMoving: Bool { alpha > Self.restAlpha }

    private var random = SystemRandomNumberGenerator()

    mutating func update(_ graph: NetworkGraph) {
        let old = Dictionary(zip(ids, zip(positions, velocities)).map { ($0.0, $0.1) }, uniquingKeysWith: { first, _ in first })
        var newPositions: [SIMD3<Float>] = []
        var newVelocities: [SIMD3<Float>] = []
        var added = 0
        for (index, node) in graph.nodes.enumerated() {
            if let (position, velocity) = old[node.id] {
                newPositions.append(position)
                newVelocities.append(velocity)
            } else {
                added += 1
                let base = graph.parent(of: index).map { newPositions[$0] } ?? .zero
                let spread: Float = index == 0 ? 0 : (node.isFile ? 6 : 25)
                newPositions.append(base + randomUnit() * spread)
                newVelocities.append(.zero)
            }
        }
        ids = graph.nodes.map(\.id)
        positions = newPositions
        velocities = newVelocities
        links = graph.links
        // Pliki są lekkie — odpychają słabiej (gęste chmurki przy urządzeniach), komputery mocno.
        weights = graph.nodes.map { $0.isFile ? 0.35 : 1 }
        if added > 0 || old.count != ids.count { alpha = max(alpha, added > 3 ? 1 : 0.5) }
    }

    /// Jeden krok symulacji. Zwraca true, jeśli coś się poruszyło.
    @discardableResult
    mutating func step() -> Bool {
        let count = positions.count
        guard count > 1, isMoving else { return false }
        var force = [SIMD3<Float>](repeating: .zero, count: count)
        // Odpychanie (każdy z każdym; przy kilkuset kulkach to ułamek milisekundy).
        let strength: Float = 260
        for i in 0..<count {
            let pi = positions[i]
            for j in (i + 1)..<count {
                var delta = pi - positions[j]
                var distance2 = simd_length_squared(delta)
                if distance2 < 0.01 {
                    delta = randomUnit() * 0.1
                    distance2 = 0.01
                }
                guard distance2 < 40_000 else { continue }
                let push = delta * (strength * weights[i] * weights[j] / (distance2 * sqrt(distance2)))
                force[i] += push
                force[j] -= push
            }
        }
        // Sprężyny połączeń.
        for link in links {
            let delta = positions[link.b] - positions[link.a]
            let distance = max(simd_length(delta), 0.01)
            let pull = delta * ((distance - link.length) / distance * 0.08)
            force[link.a] += pull * weights[link.b]
            force[link.b] -= pull * weights[link.a]
        }
        for i in 1..<count {
            force[i] -= positions[i] * 0.002 // lekki powrót do środka (odłączone kulki nie odlatują)
            velocities[i] = (velocities[i] + force[i] * alpha) * 0.6
            let speed = simd_length(velocities[i])
            if speed > 8 { velocities[i] *= 8 / speed }
            positions[i] += velocities[i]
        }
        positions[0] = .zero
        alpha *= 0.985
        return true
    }

    /// Kilka kroków od razu (np. przed pierwszym pokazaniem, żeby nie było „wybuchu”).
    mutating func settle(steps: Int) {
        for _ in 0..<steps where step() {}
    }

    func position(of id: String) -> SIMD3<Float>? {
        ids.firstIndex(of: id).map { positions[$0] }
    }

    private mutating func randomUnit() -> SIMD3<Float> {
        let v = SIMD3<Float>(Float.random(in: -1...1, using: &random), Float.random(in: -1...1, using: &random),
                             Float.random(in: -1...1, using: &random))
        let length = simd_length(v)
        return length > 0.001 ? v / length : SIMD3(1, 0, 0)
    }
}
