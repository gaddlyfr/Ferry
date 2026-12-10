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
        try await channel.send(seal(plaintext))
    }

    /// Szyfruje z kolejnym licznikiem (synchronicznie — licznik i kolejność ramek muszą się zgadzać).
    private func seal(_ plaintext: Data) throws -> Data {
        sendLock.lock()
        defer { sendLock.unlock() }
        let sealed = try MostCrypto.seal(plaintext, key: sendKey, counter: sendCounter)
        sendCounter += 1
        return sealed
    }

    func receive() async throws -> Incoming {
        let sealed = try await channel.receive()
        let plaintext: Data
        do {
            plaintext = try MostCrypto.open(sealed, key: receiveKey, counter: receiveCounter)
        } catch {
            throw MostError.protocolViolation("nie można odszyfrować")
        }
        receiveCounter += 1
        guard let kind = plaintext.first else { throw MostError.protocolViolation("pusta ramka") }
        let body = plaintext.dropFirst()
        switch kind {
        case 0x01:
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                throw MostError.protocolViolation("zły JSON")
            }
            return .message(json)
        case 0x02:
            return .chunk(Data(body))
        default:
            throw MostError.protocolViolation("nieznany rodzaj ramki")
        }
    }

    /// Czeka na wiadomość danego typu; `error` z drugiej strony zamienia na wyjątek.
    func expect(_ type: String) async throws -> [String: Any] {
        let incoming = try await receive()
        guard case let .message(json) = incoming else { throw MostError.protocolViolation("oczekiwano \(type)") }
        if json["t"] as? String == "error" {
            throw MostError.remote(code: json["code"] as? String ?? "?", message: json["message"] as? String)
        }
        guard json["t"] as? String == type else { throw MostError.protocolViolation("oczekiwano \(type)") }
        return json
    }

    func close() {
        channel.close()
    }
}
