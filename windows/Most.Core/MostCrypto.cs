using System.Buffers.Binary;
using System.Security.Cryptography;
using System.Text;

namespace Most.Core;

public enum PairMode { Pair, Paired }

/// <summary>Klucze sesji (docs/PROTOCOL.md, 3.2).</summary>
public sealed record SessionKeys(byte[] ClientToServer, byte[] ServerToClient, string? Code, byte[]? PairKey);

/// <summary>Kryptografia protokołu Most v1 — musi dawać te same wyniki co wersja na Maca (testvectors/v1.json).</summary>
public static class MostCrypto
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
        if (peerPublic.Length != 65 || peerPublic[0] != 4) throw new MostException(MostError.Protocol, "zły klucz publiczny");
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
        var c2s = Hkdf(ikm, salt, "most/1 c2s", 32);
        var s2c = Hkdf(ikm, salt, "most/1 s2c", 32);
        if (mode == PairMode.Paired) return new SessionKeys(c2s, s2c, null, null);
        return new SessionKeys(c2s, s2c, PairingCode(ecdh, salt), Hkdf(ecdh, salt, "most/1 pair", 32));
    }

    public static string PairingCode(byte[] ecdh, byte[] salt)
    {
        var value = BinaryPrimitives.ReadUInt32BigEndian(Hkdf(ecdh, salt, "most/1 code", 4)) % 1_000_000;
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
        if (sealedData.Length < 16) throw new MostException(MostError.Protocol, "za krótka ramka");
        using var aes = new AesGcm(key, 16);
        var plaintext = new byte[sealedData.Length - 16];
        try
        {
            aes.Decrypt(Nonce(counter), sealedData.AsSpan(0, plaintext.Length), sealedData.AsSpan(plaintext.Length), plaintext);
        }
        catch (CryptographicException)
        {
            throw new MostException(MostError.Protocol, "nie można odszyfrować");
        }
        return plaintext;
    }

    public static byte[] Random(int count) => RandomNumberGenerator.GetBytes(count);

    public static string Hex(ReadOnlySpan<byte> data) => Convert.ToHexString(data).ToLowerInvariant();
}

public enum MostError { Protocol, Remote, Timeout, ConnectionClosed, Declined, UnknownDevice, NotPaired, Unreachable }

public sealed class MostException(MostError error, string? code = null, string? detail = null)
    : Exception(Describe(error, code, detail))
{
    public MostError Error { get; } = error;
    /// <summary>Kod błędu drugiej strony (np. „disabled”) — przy <see cref="MostError.Remote"/>.</summary>
    public string? Code { get; } = code;

    public static string Describe(MostError error, string? code, string? detail) => error switch
    {
        MostError.Protocol => $"Błąd protokołu: {code ?? detail}",
        MostError.Remote => detail ?? DescribeCode(code ?? "?"),
        MostError.Timeout => "Brak odpowiedzi drugiego komputera.",
        MostError.ConnectionClosed => "Połączenie zostało przerwane.",
        MostError.Declined => "Parowanie odrzucone.",
        MostError.UnknownDevice => "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.",
        MostError.NotPaired => "To urządzenie nie jest sparowane.",
        MostError.Unreachable => "Nie można połączyć się z urządzeniem. Sprawdź, czy oba komputery są w tej samej sieci.",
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
        "version" => "Drugi komputer ma niezgodną wersję Most.",
        "unknown-device" => "Drugi komputer nie zna już tego urządzenia — sparuj je ponownie.",
        _ => $"Błąd drugiego komputera: {code}",
    };
}
