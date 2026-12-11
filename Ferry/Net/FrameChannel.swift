import Foundation
import Network

/// Połączenie TCP przesyłające ramki „długość u32 BE + treść” (docs/PROTOCOL.md, rozdz. 2).
final class FrameChannel: @unchecked Sendable {
    static let maxPayload = 1_048_576 + 64

    let connection: NWConnection
    private let queue = DispatchQueue(label: "ferry.channel")
    private let lock = NSLock()
    private var deadline: DispatchWorkItem?
    private var closed = false

    init(connection: NWConnection) {
        self.connection = connection
    }

    /// Adres drugiej strony (bez portu), np. „192.168.1.20”.
    var remoteHost: String? {
        if case let .hostPort(host, _) = connection.endpoint { return Self.describe(host) }
        if case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint { return Self.describe(host) }
        return nil
    }

    static func describe(_ host: NWEndpoint.Host) -> String {
        switch host {
        case let .ipv4(address):
            return "\(address)".components(separatedBy: "%").first ?? "\(address)"
        case let .ipv6(address):
            let text = "\(address)".components(separatedBy: "%").first ?? "\(address)"
            return text.hasPrefix("::ffff:") ? String(text.dropFirst(7)) : text
        case let .name(name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }

    /// Łączy się i czeka na gotowość (albo błąd / limit czasu).
    static func connect(host: String, port: UInt16, timeout: TimeInterval = 5) async throws -> FrameChannel {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw FerryError.unreachable }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = Int(timeout.rounded(.up))
            tcp.noDelay = true
        }
        let channel = FrameChannel(connection: NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters))
        do {
            try await channel.start(timeout: timeout)
        } catch {
            ConnectDiagnostics.record(host: host, port: port, channel.failure ?? .other)
            throw error
        }
        return channel
    }

    /// Przyczyna nieudanego nawiązania połączenia (ustalana w `start`).
    nonisolated(unsafe) private(set) var failure: ConnectFailure?

    private func classify(_ error: NWError?) -> ConnectFailure {
        if case .unsatisfied = connection.currentPath?.status, connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return .localNetworkDenied
        }
        guard case let .posix(code)? = error else { return .other }
        switch code {
        case .ECONNREFUSED: return .refused
        case .ETIMEDOUT: return .timeout
        case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EHOSTDOWN, .EADDRNOTAVAIL: return .noRoute
        default: return .other
        }
    }

    /// Uruchamia połączenie i czeka na stan `.ready`.
    func start(timeout: TimeInterval = 5) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once(continuation)
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    once.resume(())
                case let .failed(error):
                    self?.failure = self?.classify(error)
                    once.fail(FerryError.unreachable)
                case .cancelled:
                    once.fail(FerryError.unreachable)
                case let .waiting(error):
                    // Brak trasy albo odmowa — nie czekamy w nieskończoność.
                    self?.failure = self?.classify(error)
                    self?.connection.cancel()
                    once.fail(FerryError.unreachable)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if once.fail(FerryError.unreachable) {
                    self?.failure = .timeout
                    self?.connection.cancel()
                }
            }
        }
    }

    /// Po upływie czasu połączenie zostaje zamknięte (oczekujące odczyty kończą się błędem).
    func setTimeout(_ seconds: TimeInterval) {
        lock.lock()
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.close() }
        deadline = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func send(_ payload: Data) async throws {
        guard payload.count <= Self.maxPayload else { throw FerryError.protocolViolation("za długa ramka") }
        var frame = Data(capacity: payload.count + 4)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if error != nil { continuation.resume(throwing: FerryError.connectionClosed) } else { continuation.resume() }
            })
        }
    }

    func receive() async throws -> Data {
        let header = try await read(4)
        let length = header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard length > 0, length <= Self.maxPayload else { throw FerryError.protocolViolation("zła długość ramki") }
        return try await read(Int(length))
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else if error != nil || isComplete || data == nil || data?.count != count {
                    continuation.resume(throwing: FerryError.connectionClosed)
                }
            }
        }
    }

    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        deadline?.cancel()
        lock.unlock()
        if !wasClosed { connection.cancel() }
    }
}

/// Kontynuacja wznawiana dokładnie raz (stan połączenia może zmieniać się wiele razy).
final class Once<T>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, Error>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func resume(_ value: T) -> Bool {
        take()?.resume(returning: value) != nil
    }

    @discardableResult
    func fail(_ error: Error) -> Bool {
        take()?.resume(throwing: error) != nil
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let current = continuation
        continuation = nil
        return current
    }
}

/// Przyczyny ostatnich nieudanych połączeń pod danym adresem (odczytywane przez `FerryNode.openSession`).
enum ConnectDiagnostics {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failures: [String: ConnectFailure] = [:]

    static func record(host: String, port: UInt16, _ failure: ConnectFailure) {
        lock.withLock { failures["\(host):\(port)"] = failure }
    }

    static func take(host: String, port: UInt16) -> ConnectFailure? {
        lock.withLock { failures.removeValue(forKey: "\(host):\(port)") }
    }
}

