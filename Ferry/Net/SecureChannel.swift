import CryptoKit
import Foundation

/// Odebrana ramka szyfrowana: wiadomość JSON albo kawałek pliku.
enum Incoming {
    case message([String: Any])
    case chunk(Data)

    var type: String? {
        if case let .message(json) = self { return json["t"] as? String }
        return nil
    }
}

/// Kanał po uzgodnieniu: AES-256-GCM z osobnym kluczem i licznikiem dla każdego kierunku (PROTOCOL 3.3).
final class SecureChannel: @unchecked Sendable {
    let channel: FrameChannel
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sendCounter: UInt64 = 0
    private var receiveCounter: UInt64 = 0
    private let sendLock = NSLock()

    init(channel: FrameChannel, sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.channel = channel
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    func send(_ message: [String: Any]) async throws {
        let json = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        try await sendPlain(Data([0x01]) + json)
    }

    func send(chunk: Data) async throws {
        try await sendPlain(Data([0x02]) + chunk)
    }

    private func sendPlain(_ plaintext: Data) async throws {
        // Szyfrowanie i wysyłka pod jednym (asynchronicznym) zamkiem: licznik i kolejność ramek muszą się zgadzać,
        // także gdy wysyłają dwa zadania naraz (klatki ekranu i ruchy myszy).
        await sendOrder.lock()
        defer { sendOrder.unlock() }
        try await channel.send(seal(plaintext))
    }

    private let sendOrder = AsyncLock()

    /// Szyfruje z kolejnym licznikiem (synchronicznie — licznik i kolejność ramek muszą się zgadzać).
    private func seal(_ plaintext: Data) throws -> Data {
        sendLock.lock()
        defer { sendLock.unlock() }
        let sealed = try FerryCrypto.seal(plaintext, key: sendKey, counter: sendCounter)
        sendCounter += 1
        return sealed
    }

    func receive() async throws -> Incoming {
        let sealed = try await channel.receive()
        let plaintext: Data
        do {
            plaintext = try FerryCrypto.open(sealed, key: receiveKey, counter: receiveCounter)
        } catch {
            throw FerryError.protocolViolation("nie można odszyfrować")
        }
        receiveCounter += 1
        guard let kind = plaintext.first else { throw FerryError.protocolViolation("pusta ramka") }
        let body = plaintext.dropFirst()
        switch kind {
        case 0x01:
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw FerryError.protocolViolation("zły JSON")
            }
            return .message(json)
        case 0x02:
            return .chunk(Data(body))
        default:
            throw FerryError.protocolViolation("nieznany rodzaj ramki")
        }
    }

    /// Czeka na wiadomość danego typu; `error` z drugiej strony zamienia na wyjątek.
    func expect(_ type: String) async throws -> [String: Any] {
        try check(try await receive(), type)
    }

    /// Odpowiedź, na którą druga strona może kazać poczekać (`wait`, PROTOCOL 8.4) — każde `wait` przedłuża czas o `timeout`.
    func expectReply(_ type: String, timeout: TimeInterval) async throws -> [String: Any] {
        while true {
            channel.setTimeout(timeout)
            let incoming = try await receive()
            if case let .message(json) = incoming, json["t"] as? String == "wait" { continue }
            return try check(incoming, type)
        }
    }

    private func check(_ incoming: Incoming, _ type: String) throws -> [String: Any] {
        guard case let .message(json) = incoming else { throw FerryError.protocolViolation("oczekiwano \(type)") }
        if json["t"] as? String == "error" {
            throw FerryError.remote(code: json["code"] as? String ?? "?", message: (json["message"] as? String).map { String($0.prefix(500)) })
        }
        guard json["t"] as? String == type else { throw FerryError.protocolViolation("oczekiwano \(type)") }
        return json
    }

    func close() {
        channel.close()
    }
}

/// Prosty zamek dla zadań asynchronicznych (kolejka FIFO).
final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if locked {
                waiters.append(continuation)
                lock.unlock()
            } else {
                locked = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func unlock() {
        lock.lock()
        if waiters.isEmpty {
            locked = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

