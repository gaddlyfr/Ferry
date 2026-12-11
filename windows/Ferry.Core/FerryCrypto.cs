using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Ferry.Core;

/// <summary>Guest — gość bez parowania: tylko wysyła pliki, gdy odbiorca ma włączony tryb gościa (PROTOCOL 7.4).
/// Group — dołączanie do grupy PIN-em (PROTOCOL 9): klucze jak przy parowaniu, potem uzgodnienie z PIN-em.</summary>
public enum PairMode { Pair, Paired, Guest, Group }

/// <summary>Klucze sesji (docs/PROTOCOL.md, 3.2).</summary>
public sealed record SessionKeys(byte[] ClientToServer, byte[] ServerToClient, string? Code, byte[]? PairKey);

/// <summary>Kryptografia protokołu Ferry v1 — musi dawać te same wyniki co wersja na Maca (testvectors/v1.json).</summary>
public static class FerryCrypto
{
    public static byte[] Hkdf(byte[] ikm, byte[] salt, string info, int length) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256, ikm, length, salt, Encoding.ASCII.GetBytes(info));

    /// <summary>Nowy jednorazowy klucz ECDH P-256.</summary>
    public static ECDiffieHellman NewKey() => ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);

    /// <summary>Klucz publiczny jako 65 bajtów: 04 || X || Y.</summary>
    public static byte[] PublicKey(ECDiffieHellman key)
    {
        var q = key.ExportParameters(false).Q;
        var result = new byte[65];
        result[0] = 4;
        q.X!.CopyTo(result, 1);
        q.Y!.CopyTo(result, 33);
        return result;
    }

    public static byte[] SharedSecret(ECDiffieHellman own, byte[] peerPublic)
    {
        if (peerPublic.Length != 65 || peerPublic[0] != 4) throw new FerryException(FerryError.Protocol, "zły klucz publiczny");
        using var peer = ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = peerPublic[1..33], Y = peerPublic[33..65] },
        });
        return own.DeriveRawSecretAgreement(peer.PublicKey);
    }

    public static SessionKeys DeriveKeys(PairMode mode, byte[] ecdh, byte[] clientNonce, byte[] serverNonce, byte[]? pairedKey)
    {
        var salt = clientNonce.Concat(serverNonce).ToArray();
        var ikm = mode == PairMode.Paired ? (pairedKey ?? []).Concat(ecdh).ToArray() : ecdh;
        var c2s = Hkdf(ikm, salt, "ferry/1 c2s", 32);
        var s2c = Hkdf(ikm, salt, "ferry/1 s2c", 32);
        if (mode == PairMode.Paired) return new SessionKeys(c2s, s2c, null, null);
        return new SessionKeys(c2s, s2c, PairingCode(ecdh, salt), Hkdf(ecdh, salt, "ferry/1 pair", 32));
    }

    public static string PairingCode(byte[] ecdh, byte[] salt)
    {
        var value = BinaryPrimitives.ReadUInt32BigEndian(Hkdf(ecdh, salt, "ferry/1 code", 4)) % 1_000_000;
        return value.ToString("D6");
    }

    /// <summary>„123456” → „123 456”.</summary>
    public static string FormatCode(string code) => code.Length == 6 ? $"{code[..3]} {code[3..]}" : code;

    public static byte[] Nonce(ulong counter)
    {
        var nonce = new byte[12];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(4), counter);
        return nonce;
    }

    public static byte[] Seal(byte[] plaintext, byte[] key, ulong counter)
    {
        using var aes = new AesGcm(key, 16);
        var result = new byte[plaintext.Length + 16];
        aes.Encrypt(Nonce(counter), plaintext, result.AsSpan(0, plaintext.Length), result.AsSpan(plaintext.Length));
        return result;
    }

    public static byte[] Open(byte[] sealedData, byte[] key, ulong counter)
    {
        if (sealedData.Length < 16) throw new FerryException(FerryError.Protocol, "za krótka ramka");
        using var aes = new AesGcm(key, 16);
        var plaintext = new byte[sealedData.Length - 16];
        try
        {
            aes.Decrypt(Nonce(counter), sealedData.AsSpan(0, plaintext.Length), sealedData.AsSpan(plaintext.Length), plaintext);
        }
        catch (CryptographicException)
        {
            throw new FerryException(FerryError.Protocol, "nie można odszyfrować");
        }
        return plaintext;
    }

    public static byte[] Random(int count) => RandomNumberGenerator.GetBytes(count);

    public static string Hex(ReadOnlySpan<byte> data) => Convert.ToHexString(data).ToLowerInvariant();
}

public enum FerryError { Protocol, Remote, Timeout, ConnectionClosed, Declined, UnknownDevice, NotPaired, Unreachable }

public sealed class FerryException(FerryError error, string? code = null, string? detail = null)
    : Exception(Describe(error, code, detail))
{
    public FerryError Error { get; } = error;
    /// <summary>Kod błędu drugiej strony (np. „disabled”) — przy <see cref="FerryError.Remote"/>.</summary>
    public string? Code { get; } = code;

    public static string Describe(FerryError error, string? code, string? detail) => error switch
    {
        FerryError.Protocol => $"Błąd protokołu: {code ?? detail}",
        FerryError.Remote => detail ?? DescribeCode(code ?? "?"),
        FerryError.Timeout => "Brak odpowiedzi drugiego komputera.",
        FerryError.ConnectionClosed => "Połączenie zostało przerwane.",
        FerryError.Declined => "Parowanie odrzucone.",
        FerryError.UnknownDevice => "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.",
        FerryError.NotPaired => "To urządzenie nie jest sparowane.",
        FerryError.Unreachable => "Nie można połączyć się z urządzeniem. Sprawdź, czy oba komputery są w tej samej sieci.",
        _ => "Błąd",
    };

    public static string DescribeCode(string code) => code switch
    {
        "disabled" => "Drugi komputer ma wyłączony odbiór.",
        "checksum" => "Plik dotarł uszkodzony (zła suma kontrolna).",
        "io" => "Drugi komputer nie mógł zapisać pliku.",
        "too-big" => "Za duże dane.",
        "bad-name" => "Niedozwolona nazwa pliku.",
        "busy" => "Drugi komputer jest zajęty innym parowaniem.",
        "version" => "Drugi komputer ma niezgodną wersję Ferry.",
        "unknown-device" => "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.",
        "empty" => "Schowek drugiego komputera jest pusty.",
        "guest-off" => "Drugi komputer nie przyjmuje teraz plików od gości (tryb gościa wyłączony).",
        "not-paired" => "Ta funkcja wymaga sparowania.",
        "unsupported" => "Drugi komputer ma starszą wersję Ferry — zaktualizuj go.",
        "paused" => "Drugi komputer jest z Tobą rozłączony — na nim kliknij „Połącz”.",
        "declined" => "Drugi komputer nie przyjął plików (odrzucone albo brak odpowiedzi).",
        "kvm-busy" => "Drugi komputer sam teraz steruje wspólną myszą — najpierw wróć tam kursorem na jego ekran.",
        _ => $"Błąd drugiego komputera: {code}",
    };
}
