import CryptoKit
import Foundation

/// Dołączanie do grupy PIN-em (PROTOCOL 9): uzgodnienie klucza z hasłem (CPace na P-256).
///
/// PIN nie przechodzi przez sieć i nie da się go zgadywać „na sucho” z podsłuchanej albo podstawionej rozmowy:
/// każda rozmowa sprawdza co najwyżej jeden PIN (stąd limit błędnych prób na grupę).
enum GroupCrypto {
    /// Punkt bazowy zależny od PIN-u, grupy i rozmowy (`sid` = nonce klienta || nonce serwera).
    /// Pierwsze `ctr` (0…255), dla którego `02 || SHA-256(…)` jest punktem krzywej.
    static func generator(pin: String, group: String, sid: Data) -> P256.KeyAgreement.PublicKey? {
        let groupBytes = Data(group.utf8), pinBytes = Data(pin.utf8)
        guard groupBytes.count < 256, pinBytes.count < 256 else { return nil }
        for counter in 0...255 {
            var input = Data("ferry/1 group-gen".utf8)
            input.append(sid)
            input.append(UInt8(groupBytes.count))
            input.append(groupBytes)
            input.append(UInt8(pinBytes.count))
            input.append(pinBytes)
            input.append(UInt8(counter))
            let x = Data(SHA256.hash(data: input))
            if let point = try? P256.KeyAgreement.PublicKey(compressedRepresentation: Data([2]) + x) { return point }
        }
        return nil
    }

    /// x(s·P) — 32 bajty.
    static func multiply(_ secret: P256.KeyAgreement.PrivateKey, _ point: P256.KeyAgreement.PublicKey) throws -> Data {
        try secret.sharedSecretFromKeyAgreement(with: point).withUnsafeBytes { Data($0) }
    }

    /// Wiadomość `group-y`: x(s·G).
    static func share(secret: P256.KeyAgreement.PrivateKey, generator: P256.KeyAgreement.PublicKey) throws -> Data {
        try multiply(secret, generator)
    }

    /// Wspólny sekret z `y` drugiej strony (punkt o współrzędnej x = y; znak bez znaczenia, bo x(−P) = x(P)).
    static func shared(secret: P256.KeyAgreement.PrivateKey, theirs y: Data) throws -> Data {
        guard y.count == 32, let point = try? P256.KeyAgreement.PublicKey(compressedRepresentation: Data([2]) + y) else {
            throw FerryError.protocolViolation("zły group-y")
        }
        return try multiply(secret, point)
    }

    /// Klucz rozmowy związany z całym zapisem: klucze z `hello` i obie wartości `y`.
    static func sessionKey(shared: Data, sid: Data, clientKey: Data, serverKey: Data, clientY: Data, serverY: Data) -> Data {
        let transcript = Data(SHA256.hash(data: clientKey + serverKey + clientY + serverY))
        return FerryCrypto.hkdf(shared, salt: sid + transcript, info: "ferry/1 group isk", count: 32)
    }

    /// Potwierdzenie: HMAC-SHA256(isk, "client" | "server").
    static func confirmation(_ isk: Data, client: Bool) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data((client ? "client" : "server").utf8), using: SymmetricKey(data: isk)))
    }

    static func confirms(_ mac: Data, isk: Data, client: Bool) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data((client ? "client" : "server").utf8),
                                               using: SymmetricKey(data: isk))
    }

    /// Klucz parowania zapisywany po udanym dołączeniu (jak `K` z PROTOCOL 3.2).
    static func pairKey(_ isk: Data, sid: Data) -> Data {
        FerryCrypto.hkdf(isk, salt: sid, info: "ferry/1 group pair", count: 32)
    }

    /// Nowy PIN: 6 losowych cyfr.
    static func randomPIN() -> String {
        String(format: "%06u", UInt32.random(in: 0..<1_000_000))
    }

    /// PIN: 4–8 cyfr (spacje pomijane).
    static func normalizePIN(_ text: String) -> String? {
        let digits = text.filter { !$0.isWhitespace }
        guard (4...8).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return digits
    }
}
