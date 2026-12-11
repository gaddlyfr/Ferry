import Foundation

/// Kolejka zdarzeń myszy i klawiatury do drugiego komputera.
/// Jedno zadanie wysyła po kolei (osobne `Task {}` na każde zdarzenie mogły się wyprzedzać — np. puszczenie przycisku
/// przed wciśnięciem), a gdy sieć nie nadąża, kolejne ruchy i przewinięcia łączą się w jedno zamiast się kolejkować.
final class InputPump: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [InputEvent] = []
    private var wake: AsyncStream<Void>.Continuation?

    /// `send` rzuca błąd = połączenie zerwane, kolejka się kończy.
    init(send: @escaping @Sendable (InputEvent) async throws -> Void) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = continuation
        Task.detached(priority: .userInitiated) { [weak self] in
            for await _ in stream {
                while let batch = self?.take(), !batch.isEmpty {
                    for event in batch {
                        do { try await send(event) } catch {
                            self?.finish()
                            return
                        }
                    }
                }
            }
        }
    }

    deinit {
        wake?.finish()
    }

    func push(_ event: InputEvent) {
        lock.lock()
        guard wake != nil else {
            lock.unlock()
            return
        }
        switch (pending.last, event) {
        case let (.relative(px, py)?, .relative(dx, dy)):
            pending[pending.count - 1] = .relative(dx: px + dx, dy: py + dy)
        case (.move?, .move):
            pending[pending.count - 1] = event
        case let (.scroll(px, py)?, .scroll(dx, dy)):
            pending[pending.count - 1] = .scroll(dx: px + dx, dy: py + dy)
        default:
            // Zabezpieczenie przed zapchaniem przy zerwanej sieci (klawisze/przyciski i tak puszcza druga strona na końcu sesji).
            if pending.count < 2000 { pending.append(event) }
        }
        let wake = wake
        lock.unlock()
        wake?.yield()
    }

    /// Koniec — niewysłane zdarzenia przepadają.
    func finish() {
        lock.lock()
        let wake = wake
        self.wake = nil
        pending = []
        lock.unlock()
        wake?.finish()
    }

    private func take() -> [InputEvent] {
        lock.lock()
        defer { lock.unlock() }
        let batch = pending
        pending = []
        return batch
    }
}
