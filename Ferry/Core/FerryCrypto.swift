import CryptoKit
import Foundation

/// Kryptografia protokołu Ferry v1 (docs/PROTOCOL.md, rozdz. 3).
enum FerryCrypto {
    enum Mode: String, Sendable {
        case pair
        case paired
        /// Gość bez parowania: tylko wysyła pliki, gdy odbiorca ma włączony tryb gościa (PROTOCOL 7.4).
        case guest
        /// Dołączenie do grupy PIN-em (PROTOCOL 9) — klucze jak przy parowaniu, potem uzgodnienie z PIN-em.
        case group
    }

    /// Klucze sesji wyprowadzone z ECDH.
    struct SessionKeys: Sendable {
        let clientToServer: SymmetricKey
        let serverToClient: SymmetricKey
        /// 6 cyfr — tylko przy parowaniu.
        let code: String?
        /// Klucz zapisywany po udanym parowaniu (32 bajty).
        let pairKey: Data?
    }

    static func hkdf(_ ikm: Data, salt: Data, info: String, count: Int) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(info.utf8), outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }

    /// Współdzielony sekret ECDH P-256 (32 bajty, współrzędna X).
    static func sharedSecret(_ privateKey: P256.KeyAgreement.PrivateKey, peerPublicKey: Data) throws -> Data {
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: peerPublicKey)
        return try privateKey.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
    }

    static func deriveKeys(mode: Mode, ecdh: Data, clientNonce: Data, serverNonce: Data, pairedKey: Data?) -> SessionKeys {
        let salt = clientNonce + serverNonce
        let ikm = mode == .paired ? (pairedKey ?? Data()) + ecdh : ecdh
        let c2s = SymmetricKey(data: hkdf(ikm, salt: salt, info: "ferry/1 c2s", count: 32))
        let s2c = SymmetricKey(data: hkdf(ikm, salt: salt, info: "ferry/1 s2c", count: 32))
        guard mode != .paired else { return SessionKeys(clientToServer: c2s, serverToClient: s2c, code: nil, pairKey: nil) }
        return SessionKeys(clientToServer: c2s, serverToClient: s2c, code: pairingCode(ecdh: ecdh, salt: salt),
                           pairKey: hkdf(ecdh, salt: salt, info: "ferry/1 pair", count: 32))
    }

    static func pairingCode(ecdh: Data, salt: Data) -> String {
        let bytes = hkdf(ecdh, salt: salt, info: "ferry/1 code", count: 4)
        let value = bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
        return String(format: "%06u", value)
    }

    /// „123456” → „123 456”.
    static func formatCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    static func nonce(counter: UInt64) -> AES.GCM.Nonce {
        var data = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { data.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: data) // 12 bajtów — zawsze poprawne
    }

    static func seal(_ plaintext: Data, key: SymmetricKey, counter: UInt64) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce(counter: counter))
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: SymmetricKey, counter: UInt64) throws -> Data {
        guard sealed.count >= 16 else { throw FerryError.protocolViolation("za krótka ramka") }
        let box = try AES.GCM.SealedBox(nonce: nonce(counter: counter), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return try AES.GCM.open(box, using: key)
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess, "Brak losowości systemu")
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum FerryError: LocalizedError, Equatable {
    case protocolViolation(String)
    case remote(code: String, message: String?)
    case timeout
    case connectionClosed
    case declined
    case unknownDevice
    case notPaired
    case unreachable

    var errorDescription: String? {
        switch self {
        case let .protocolViolation(detail): String(localized: "Błąd protokołu: \(detail)")
        case let .remote(code, message): message ?? Self.describe(code)
        case .timeout: String(localized: "Brak odpowiedzi drugiego komputera.")
        case .connectionClosed: String(localized: "Połączenie zostało przerwane.")
        case .declined: String(localized: "Parowanie odrzucone.")
        case .unknownDevice: String(localized: "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.")
        case .notPaired: String(localized: "To urządzenie nie jest sparowane.")
        case .unreachable: String(localized: "Nie można połączyć się z urządzeniem. Sprawdź, czy oba komputery są w tej samej sieci.")
        }
    }

    /// Zerwane połączenie / brak sieci — warto spróbować jeszcze raz.
    var isTransient: Bool {
        switch self {
        case .connectionClosed, .unreachable, .timeout: true
        default: false
        }
    }

    static func describe(_ code: String) -> String {
        switch code {
        case "disabled": String(localized: "Drugi komputer ma wyłączony odbiór.")
        case "checksum": String(localized: "Plik dotarł uszkodzony (zła suma kontrolna).")
        case "io": String(localized: "Drugi komputer nie mógł zapisać pliku.")
        case "too-big": String(localized: "Za duże dane.")
        case "bad-name": String(localized: "Niedozwolona nazwa pliku.")
        case "busy": String(localized: "Drugi komputer jest zajęty innym parowaniem.")
        case "version": String(localized: "Drugi komputer ma niezgodną wersję Ferry.")
        case "unknown-device": String(localized: "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.")
        case "unsupported": String(localized: "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.")
        case "missing": String(localized: "Pliku już nie ma.")
        case "no-control": String(localized: "Drugi komputer nie pozwala na sterowanie.")
        case "empty": String(localized: "Schowek drugiego komputera jest pusty.")
        case "paused": String(localized: "Drugi komputer jest z Tobą rozłączony — na nim kliknij „Połącz”.")
        case "kvm-busy": String(localized: "Drugi komputer sam teraz steruje wspólną myszą — najpierw wróć tam kursorem na jego ekran.")
        case "declined": String(localized: "Drugi komputer nie przyjął plików (odrzucone albo brak odpowiedzi).")
        case "guest-off": String(localized: "Drugi komputer nie przyjmuje teraz plików od gości (tryb gościa wyłączony).")
        case "not-paired": String(localized: "Ta funkcja wymaga sparowania.")
        case "pin": String(localized: "Zły PIN grupy.")
        case "no-group": String(localized: "Ten komputer nie należy już do tej grupy.")
        case "group-locked": String(localized: "Grupa na drugim komputerze jest zablokowana po zbyt wielu błędnych PIN-ach — tam kliknij „Odblokuj”.")
        default: String(localized: "Błąd drugiego komputera: \(code)")
        }
    }
}
