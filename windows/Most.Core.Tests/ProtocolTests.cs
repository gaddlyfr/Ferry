using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Most.Core;
using Xunit;

namespace Most.Core.Tests;

/// <summary>Wspólne wektory z testvectors/v1.json (wygenerowane CryptoKit na Macu) — dowód zgodności z wersją Swift.</summary>
public class ProtocolTests
{
    private static readonly JsonObject V = (JsonObject)JsonNode.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "v1.json")))!;

    private static byte[] Hex(JsonNode? node) => Convert.FromHexString(node!.GetValue<string>());

    private static ECDiffieHellman Private(string field, string publicField)
    {
        var pub = Hex(V[publicField]);
        return ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            D = Hex(V[field]),
            Q = new ECPoint { X = pub[1..33], Y = pub[33..] },
        });
    }

    [Fact]
    public void KeyDerivationMatchesVectors()
    {
        using var client = Private("clientPrivate", "clientPublic");
        using var server = Private("serverPrivate", "serverPublic");
        Assert.Equal(Hex(V["clientPublic"]), MostCrypto.PublicKey(client));
        var ecdh = MostCrypto.SharedSecret(client, Hex(V["serverPublic"]));
        Assert.Equal(Hex(V["ecdh"]), ecdh);
        Assert.Equal(ecdh, MostCrypto.SharedSecret(server, Hex(V["clientPublic"])));

        var pair = V["pair"]!.AsObject();
        var pairKeys = MostCrypto.DeriveKeys(PairMode.Pair, ecdh, Hex(V["clientNonce"]), Hex(V["serverNonce"]), null);
        Assert.Equal(pair["code"]!.GetValue<string>(), pairKeys.Code);
        Assert.Equal(Hex(pair["key"]), pairKeys.PairKey);
        Assert.Equal(Hex(pair["c2s"]), pairKeys.ClientToServer);
        Assert.Equal(Hex(pair["s2c"]), pairKeys.ServerToClient);

        var paired = V["paired"]!.AsObject();
        var keys = MostCrypto.DeriveKeys(PairMode.Paired, ecdh, Hex(V["clientNonce"]), Hex(V["serverNonce"]), Hex(paired["key"]));
        Assert.Null(keys.Code);
        Assert.Equal(Hex(paired["c2s"]), keys.ClientToServer);
        Assert.Equal(Hex(paired["s2c"]), keys.ServerToClient);
    }

    [Fact]
    public void FramesMatchVectors()
    {
        var paired = V["paired"]!.AsObject();
        foreach (var node in V["frames"]!.AsArray())
        {
            var frame = node!.AsObject();
            var key = Hex(paired[frame["direction"]!.GetValue<string>()]);
            var counter = frame["counter"]!.GetValue<ulong>();
            Assert.Equal(Hex(frame["sealed"]), MostCrypto.Seal(Hex(frame["plaintext"]), key, counter));
            Assert.Equal(Hex(frame["plaintext"]), MostCrypto.Open(Hex(frame["sealed"]), key, counter));
            Assert.Throws<MostException>(() => MostCrypto.Open(Hex(frame["sealed"]), key, counter + 1));
        }
    }

    [Fact]
    public void FileNamesMatchVectors()
    {
        foreach (var node in V["fileNames"]!.AsArray())
        {
            var entry = node!.AsObject();
            Assert.Equal(entry["out"]!.GetValue<string>(), FileNames.Sanitize(entry["in"]!.GetValue<string>()));
        }
    }

    [Fact]
    public void UniqueNames()
    {
        var dir = Directory.CreateTempSubdirectory("most-names-").FullName;
        try
        {
            Assert.Equal("a.txt", FileNames.Unique("a.txt", dir));
            File.WriteAllText(Path.Combine(dir, "a.txt"), "");
            File.WriteAllText(Path.Combine(dir, "a (1).txt"), "");
            Assert.Equal("a (2).txt", FileNames.Unique("a.txt", dir));
            Assert.Equal("", FileNames.Split(".bashrc").Ext);
            Assert.Equal("012 345", MostCrypto.FormatCode("012345"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void BeaconParsing()
    {
        var beacon = Beacon.Parse(Beacon.Payload(new LocalIdentity("abc", "PC"), 47800), "10.0.0.2");
        Assert.Equal("abc", beacon?.Id);
        Assert.Equal("windows", beacon?.Platform);
        Assert.Equal(47800, beacon?.Port);
        Assert.Null(Beacon.Parse("{\"most\":2,\"id\":\"x\",\"port\":1}"u8.ToArray(), "x"));
        Assert.Null(Beacon.Parse("śmieci"u8.ToArray(), "x"));
    }
}
