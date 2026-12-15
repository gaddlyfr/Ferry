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
    // 1.8 (PROTOCOL 9): grupy — dołączanie PIN-em, grupy w rozgłoszeniu.
    static let group = "group"
    // 1.8.1 (PROTOCOL 9.7, 9.8): wspólny folder grupy (pole „group” w sync-*) i nadawanie ekranu grupie. Osobne funkcje:
    // 1.8.0 pominąłby pole „group” i zsynchronizował folder grupy z folderem pary.
    static let groupSync = "group-sync"
    static let groupScreen = "group-screen"
    // Mac 2.3 (PROTOCOL 7.6, 7.7): tekst sformatowany w schowku, pliki skopiowane do schowka.
    static let clipRich = "clip-rich"
    static let clipFiles = "clip-files"
    // Mac 2.3 (PROTOCOL 7.8): małe pliki bez czekania na `offset` i `ok` po każdym.
    static let pipeline = "pipeline"
    static let all: Set<String> = [resume, clipImage, sync, screen, screenConfig, h264, kvm, status, clipGet, displays, kvmDrag, wait, pause,
                                   group, groupSync, groupScreen, clipRich, clipFiles, pipeline]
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
    /// Tylko `mode: "group"` od klienta: id grupy, do której dołącza (PROTOCOL 9).
    var group: String?

    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    var json: [String: Any] {
        var json: [String: Any] = ["t": "hello", "v": 1, "id": id, "name": name, "platform": platform, "mode": mode.rawValue,
                                   "key": key.base64EncodedString(), "nonce": nonce.base64EncodedString()]
        if !caps.isEmpty { json["caps"] = caps.sorted() }
        if let app { json["app"] = app }
        if let group { json["group"] = group }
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
        self.group = (json["group"] as? String).flatMap { $0.isEmpty || $0.count > 64 ? nil : $0.lowercased() }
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
    /// `mode: "group"`: sid i klucze z `hello` (do uzgodnienia z PIN-em, PROTOCOL 9).
    var sid = Data()
    var clientKey = Data()
    var serverKey = Data()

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

    /// Dołączenie do grupy (PROTOCOL 9): po `hello` trzeba jeszcze uzgodnić PIN (`FerryNode.runGroupJoin`).
    static func clientGroup(_ channel: FrameChannel, identity: LocalIdentity, group: String) async throws -> Session {
        try await client(channel, identity: identity, mode: .group, group: group, keyFor: { _ in nil })
    }

    private static func client(_ channel: FrameChannel, identity: LocalIdentity, mode: FerryCrypto.Mode, group: String? = nil,
                               keyFor: (String) -> Data?) async throws -> Session {
        let privateKey = P256.KeyAgreement.PrivateKey()
        var hello = Hello(id: identity.id, name: identity.name, platform: identity.platform, mode: mode,
                          key: privateKey.publicKey.x963Representation, nonce: FerryCrypto.randomBytes(32), caps: identity.caps,
                          app: Hello.appVersion)
        hello.group = group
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
                       caps: identity.caps.intersection(reply.caps), sid: hello.nonce + reply.nonce,
                       clientKey: hello.key, serverKey: reply.key)
    }

    /// Strona nasłuchująca. `keyFor` zwraca zapisany klucz urządzenia; `canPair` — czy wolno teraz parować;
    /// `canGuest` — czy tryb gościa jest włączony (PROTOCOL 7.4); `canJoinGroup` — nil albo kod błędu (PROTOCOL 9).
    static func server(
        _ channel: FrameChannel,
        identity: LocalIdentity,
        keyFor: (String) -> Data?,
        canPair: () -> Bool,
        canGuest: () -> Bool = { false },
        canJoinGroup: (String) -> String? = { _ in "no-group" }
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
        } else if request.mode == .group {
            if let refusal = canJoinGroup(request.group ?? "") {
                try? await channel.send(plain(["t": "error", "code": refusal]))
                throw FerryError.remote(code: refusal, message: nil)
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
                       caps: identity.caps.intersection(request.caps), sid: request.nonce + reply.nonce,
                       clientKey: request.key, serverKey: reply.key)
    }
}
