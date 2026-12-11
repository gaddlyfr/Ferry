import CryptoKit
import Foundation

/// To urządzenie w protokole.
struct LocalIdentity: Sendable, Equatable {
    var id: String
    var name: String
    var platform: String = "mac"
    /// Obsługiwane rozszerzenia (PROTOCOL 6). Puste = zachowanie wersji 1.0.
    var caps: Set<String> = Caps.all
}

/// Rozszerzenia protokołu 1.1.
enum Caps {
    static let resume = "resume"
    static let clipImage = "clip-image"
    static let sync = "sync"
    static let screen = "screen"
    static let screenConfig = "screen-config"
    static let h264 = "h264"
    static let kvm = "kvm"
    // 1.4 (PROTOCOL 7)
    static let status = "status"
    static let clipGet = "clip-get"
    static let displays = "displays"
    static let kvmDrag = "kvm-drag"
    // 1.7 (PROTOCOL 8.4): odbiorca może podtrzymywać czekanie na decyzję użytkownika wiadomościami `wait`.
    static let wait = "wait"
    // 1.7.1 (PROTOCOL 8.5): powiadomienie „rozłączyłem Cię / połączyłem z powrotem”.
    static let pause = "pause"
    static let all: Set<String> = [resume, clipImage, sync, screen, screenConfig, h264, kvm, status, clipGet, displays, kvmDrag, wait, pause]
}

/// Wiadomość `hello` (PROTOCOL 3.1).
struct Hello: Sendable, Equatable {
    var id: String
    var name: String
    var platform: String
    var mode: FerryCrypto.Mode
    var key: Data
    var nonce: Data
    var caps: Set<String> = []
    /// Wersja aplikacji (do diagnozy; opcjonalna).
    var app: String?

    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var json: [String: Any] {
        var json: [String: Any] = ["t": "hello", "v": 1, "id": id, "name": name, "platform": platform, "mode": mode.rawValue,
                                   "key": key.base64EncodedString(), "nonce": nonce.base64EncodedString()]
        if !caps.isEmpty { json["caps"] = caps.sorted() }
        if let app { json["app"] = app }
        return json
    }

    init(id: String, name: String, platform: String, mode: FerryCrypto.Mode, key: Data, nonce: Data, caps: Set<String> = [], app: String? = nil) {
        self.app = app
        self.id = id
        self.name = name
        self.platform = platform
        self.mode = mode
        self.key = key
        self.nonce = nonce
        self.caps = caps
    }

    init(json: [String: Any]) throws {
        if json["t"] as? String == "error" {
            throw FerryError.remote(code: json["code"] as? String ?? "?", message: json["message"] as? String)
        }
        guard json["t"] as? String == "hello" else { throw FerryError.protocolViolation("oczekiwano hello") }
        guard (json["v"] as? Int) == 1 else { throw FerryError.remote(code: "version", message: nil) }
        guard let id = json["id"] as? String, !id.isEmpty, id.count <= 64,
              let modeText = json["mode"] as? String, let mode = FerryCrypto.Mode(rawValue: modeText),
              let key = (json["key"] as? String).flatMap({ Data(base64Encoded: $0) }), key.count == 65,
              let nonce = (json["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }), nonce.count == 32 else {
            throw FerryError.protocolViolation("zły hello")
        }
        self.id = id.lowercased()
        self.name = String((json["name"] as? String ?? "?").prefix(64))
        self.platform = (json["platform"] as? String) == "windows" ? "windows" : "mac"
        self.mode = mode
        self.key = key
        self.nonce = nonce
        self.caps = Set((json["caps"] as? [Any] ?? []).compactMap { $0 as? String })
        self.app = (json["app"] as? String).map { String($0.prefix(32)) }
    }
}

/// Wynik uzgodnienia: kanał szyfrowany + kim jest druga strona.
struct Session {
    let channel: SecureChannel
    let peer: Hello
    let mode: FerryCrypto.Mode
    /// Tylko przy parowaniu.
    let code: String?
    let pairKey: Data?
    /// Rozszerzenia dostępne w tej sesji (obie strony je mają).
    var caps: Set<String> = []

    func has(_ cap: String) -> Bool { caps.contains(cap) }
}

enum Handshake {
    static func plain(_ json: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])
    }

    static func parse(_ data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FerryError.protocolViolation("zły JSON")
        }
        return json
    }

    /// Strona łącząca się. `pairedKey` = nil → parowanie.
    static func client(_ channel: FrameChannel, identity: LocalIdentity, pairedKey: Data?) async throws -> Session {
        try await client(channel, identity: identity, mode: pairedKey == nil ? .pair : .paired, keyFor: { _ in pairedKey })
    }

    /// Połączenie sparowane z urządzeniem, którego jeszcze nie znamy (np. adres wpisany ręcznie): klucz wybierany
    /// po `id` z odpowiedzi serwera (PROTOCOL 7.0). Brak klucza → `unknownDevice`.
    static func clientAny(_ channel: FrameChannel, identity: LocalIdentity, keyFor: (String) -> Data?) async throws -> Session {
        try await client(channel, identity: identity, mode: .paired, keyFor: keyFor)
    }

    /// Gość (bez parowania, PROTOCOL 7.4) — odbiorca musi mieć włączony tryb gościa.
    static func clientGuest(_ channel: FrameChannel, identity: LocalIdentity) async throws -> Session {
        try await client(channel, identity: identity, mode: .guest, keyFor: { _ in nil })
    }

    private static func client(_ channel: FrameChannel, identity: LocalIdentity, mode: FerryCrypto.Mode,
                               keyFor: (String) -> Data?) async throws -> Session {
        let privateKey = P256.KeyAgreement.PrivateKey()
        let hello = Hello(id: identity.id, name: identity.name, platform: identity.platform, mode: mode,
                          key: privateKey.publicKey.x963Representation, nonce: FerryCrypto.randomBytes(32), caps: identity.caps,
                          app: Hello.appVersion)
        try await channel.send(plain(hello.json))
        let replyData = try await channel.receive()
        let reply = try Hello(json: parse(replyData))
        var pairedKey: Data?
        if mode == .paired {
            guard let key = keyFor(reply.id) else { throw FerryError.unknownDevice }
            pairedKey = key
        }
        let ecdh = try FerryCrypto.sharedSecret(privateKey, peerPublicKey: reply.key)
        let keys = FerryCrypto.deriveKeys(mode: mode, ecdh: ecdh, clientNonce: hello.nonce, serverNonce: reply.nonce, pairedKey: pairedKey)
        let secure = SecureChannel(channel: channel, sendKey: keys.clientToServer, receiveKey: keys.serverToClient)
        if mode == .paired {
            try await secure.send(["t": "auth"])
            do {
                _ = try await secure.expect("auth")
            } catch FerryError.connectionClosed, FerryError.protocolViolation {
                // Serwer nie odszyfrował naszego „auth” — klucze się nie zgadzają.
                throw FerryError.unknownDevice
            }
        }
        return Session(channel: secure, peer: reply, mode: mode, code: keys.code, pairKey: keys.pairKey,
                       caps: identity.caps.intersection(reply.caps))
    }

    /// Strona nasłuchująca. `keyFor` zwraca zapisany klucz urządzenia; `canPair` — czy wolno teraz parować;
    /// `canGuest` — czy tryb gościa jest włączony (PROTOCOL 7.4).
    static func server(
        _ channel: FrameChannel,
        identity: LocalIdentity,
        keyFor: (String) -> Data?,
        canPair: () -> Bool,
        canGuest: () -> Bool = { false }
    ) async throws -> Session {
        let request: Hello
        do {
            let requestData = try await channel.receive()
            request = try Hello(json: parse(requestData))
        } catch FerryError.remote(code: "version", _) {
            try? await channel.send(plain(["t": "error", "code": "version"]))
            throw FerryError.remote(code: "version", message: nil)
        }
        var pairedKey: Data?
        if request.mode == .paired {
            guard let key = keyFor(request.id) else {
                try? await channel.send(plain(["t": "error", "code": "unknown-device"]))
                throw FerryError.unknownDevice
            }
            pairedKey = key
        } else if request.mode == .guest {
            guard canGuest() else {
                try? await channel.send(plain(["t": "error", "code": "guest-off"]))
                throw FerryError.remote(code: "guest-off", message: nil)
            }
        } else if !canPair() {
            try? await channel.send(plain(["t": "error", "code": "busy"]))
            throw FerryError.remote(code: "busy", message: nil)
        }
        let privateKey = P256.KeyAgreement.PrivateKey()
        let reply = Hello(id: identity.id, name: identity.name, platform: identity.platform, mode: request.mode,
                          key: privateKey.publicKey.x963Representation, nonce: FerryCrypto.randomBytes(32), caps: identity.caps,
                          app: Hello.appVersion)
        let ecdh = try FerryCrypto.sharedSecret(privateKey, peerPublicKey: request.key)
        try await channel.send(plain(reply.json))
        let keys = FerryCrypto.deriveKeys(mode: request.mode, ecdh: ecdh, clientNonce: request.nonce, serverNonce: reply.nonce,
                                         pairedKey: pairedKey)
        let secure = SecureChannel(channel: channel, sendKey: keys.serverToClient, receiveKey: keys.clientToServer)
        if request.mode == .paired {
            _ = try await secure.expect("auth")
            try await secure.send(["t": "auth"])
        }
        return Session(channel: secure, peer: request, mode: request.mode, code: keys.code, pairKey: keys.pairKey,
                       caps: identity.caps.intersection(request.caps))
    }
}
