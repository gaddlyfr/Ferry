using System.Numerics;
using System.Security.Cryptography;
using System.Text;

namespace Ferry.Core;

/// <summary>Dołączanie do grupy PIN-em (PROTOCOL 9): uzgodnienie klucza z hasłem (CPace na P-256) — jak GroupCrypto.swift.
/// PIN nie idzie przez sieć, a każda rozmowa sprawdza najwyżej jeden PIN.</summary>
public static class GroupCrypto
{
    private static readonly BigInteger P = BigInteger.Parse("0ffffffff00000001000000000000000000000000ffffffffffffffffffffffff", System.Globalization.NumberStyles.HexNumber);
    private static readonly BigInteger B = BigInteger.Parse("05ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b", System.Globalization.NumberStyles.HexNumber);

    /// <summary>Punkt o współrzędnej X i parzystym Y (postać skompresowana 02 || x); null, gdy nie leży na krzywej.
    /// p ≡ 3 (mod 4) → pierwiastek = a^((p+1)/4).</summary>
    public static ECPoint? Decompress(ReadOnlySpan<byte> x)
    {
        if (x.Length != 32) return null;
        var bx = new BigInteger(x, isUnsigned: true, isBigEndian: true);
        if (bx >= P) return null;
        var rhs = Mod(BigInteger.ModPow(bx, 3, P) - 3 * bx + B);
        var y = BigInteger.ModPow(rhs, (P + 1) / 4, P);
        if (BigInteger.ModPow(y, 2, P) != rhs) return null;
        if (!y.IsEven) y = P - y;
        return new ECPoint { X = x.ToArray(), Y = Bytes32(y) };
    }

    private static BigInteger Mod(BigInteger v) => (v % P + P) % P;

    private static byte[] Bytes32(BigInteger v)
    {
        var raw = v.ToByteArray(isUnsigned: true, isBigEndian: true);
        var result = new byte[32];
        raw.CopyTo(result, 32 - raw.Length);
        return result;
    }

    /// <summary>Punkt bazowy zależny od PIN-u, grupy i rozmowy: pierwsze ctr (0…255), dla którego
    /// 02 || SHA-256("ferry/1 group-gen" || sid || u8 len || id || u8 len || PIN || ctr) jest punktem krzywej.</summary>
    public static ECPoint? Generator(string pin, string group, byte[] sid)
    {
        byte[] g = Encoding.UTF8.GetBytes(group), p = Encoding.UTF8.GetBytes(pin);
        if (g.Length >= 256 || p.Length >= 256) return null;
        for (int counter = 0; counter <= 255; counter++)
        {
            var input = new List<byte>(Encoding.ASCII.GetBytes("ferry/1 group-gen"));
            input.AddRange(sid);
            input.Add((byte)g.Length);
            input.AddRange(g);
            input.Add((byte)p.Length);
            input.AddRange(p);
            input.Add((byte)counter);
            if (Decompress(SHA256.HashData(input.ToArray())) is { } point) return point;
        }
        return null;
    }

    /// <summary>Losowy skalar (klucz ECDH P-256).</summary>
    public static ECDiffieHellman NewSecret() => ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);

    /// <summary>Skalar z bajtów (wektory testowe).</summary>
    public static ECDiffieHellman SecretFrom(byte[] d) =>
        ECDiffieHellman.Create(new ECParameters { Curve = ECCurve.NamedCurves.nistP256, D = d });

    /// <summary>x(s·P) — 32 bajty (ECDH z samą współrzędną X).</summary>
    public static byte[] Multiply(ECDiffieHellman secret, ECPoint point)
    {
        using var other = ECDiffieHellman.Create(new ECParameters { Curve = ECCurve.NamedCurves.nistP256, Q = point });
        return secret.DeriveRawSecretAgreement(other.PublicKey);
    }

    /// <summary>Wiadomość group-y: x(s·G).</summary>
    public static byte[] Share(ECDiffieHellman secret, ECPoint generator) => Multiply(secret, generator);

    /// <summary>Wspólny sekret z y drugiej strony (punkt o x = y; znak bez znaczenia, bo x(−P) = x(P)).</summary>
    public static byte[] Shared(ECDiffieHellman secret, byte[] theirY) =>
        Decompress(theirY) is { } point ? Multiply(secret, point) : throw new FerryException(FerryError.Protocol, "zły group-y");

    /// <summary>Klucz rozmowy związany z zapisem: klucze z hello i obie wartości y.</summary>
    public static byte[] SessionKey(byte[] shared, byte[] sid, byte[] clientKey, byte[] serverKey, byte[] clientY, byte[] serverY)
    {
        var transcript = SHA256.HashData([.. clientKey, .. serverKey, .. clientY, .. serverY]);
        return FerryCrypto.Hkdf(shared, [.. sid, .. transcript], "ferry/1 group isk", 32);
    }

    public static byte[] Confirmation(byte[] isk, bool client) => HMACSHA256.HashData(isk, Encoding.ASCII.GetBytes(client ? "client" : "server"));

    public static bool Confirms(byte[] mac, byte[] isk, bool client) =>
        CryptographicOperations.FixedTimeEquals(mac, Confirmation(isk, client));

    /// <summary>Klucz parowania po udanym dołączeniu (jak K z PROTOCOL 3.2).</summary>
    public static byte[] PairKey(byte[] isk, byte[] sid) => FerryCrypto.Hkdf(isk, sid, "ferry/1 group pair", 32);

    /// <summary>Nowy PIN: 6 losowych cyfr.</summary>
    public static string RandomPin() => RandomNumberGenerator.GetInt32(0, 1_000_000).ToString("D6");

    /// <summary>PIN: 4–8 cyfr (spacje pomijane); null, gdy niepoprawny.</summary>
    public static string? NormalizePin(string text)
    {
        var digits = new string(text.Where(c => !char.IsWhiteSpace(c)).ToArray());
        return digits.Length is >= 4 and <= 8 && digits.All(char.IsAsciiDigit) ? digits : null;
    }
}
