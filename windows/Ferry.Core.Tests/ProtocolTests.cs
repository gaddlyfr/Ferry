using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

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
        Assert.Equal(Hex(V["clientPublic"]), FerryCrypto.PublicKey(client));
        var ecdh = FerryCrypto.SharedSecret(client, Hex(V["serverPublic"]));
        Assert.Equal(Hex(V["ecdh"]), ecdh);
        Assert.Equal(ecdh, FerryCrypto.SharedSecret(server, Hex(V["clientPublic"])));

        var pair = V["pair"]!.AsObject();
        var pairKeys = FerryCrypto.DeriveKeys(PairMode.Pair, ecdh, Hex(V["clientNonce"]), Hex(V["serverNonce"]), null);
        Assert.Equal(pair["code"]!.GetValue<string>(), pairKeys.Code);
        Assert.Equal(Hex(pair["key"]), pairKeys.PairKey);
        Assert.Equal(Hex(pair["c2s"]), pairKeys.ClientToServer);
        Assert.Equal(Hex(pair["s2c"]), pairKeys.ServerToClient);

        var paired = V["paired"]!.AsObject();
        var keys = FerryCrypto.DeriveKeys(PairMode.Paired, ecdh, Hex(V["clientNonce"]), Hex(V["serverNonce"]), Hex(paired["key"]));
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
            Assert.Equal(Hex(frame["sealed"]), FerryCrypto.Seal(Hex(frame["plaintext"]), key, counter));
            Assert.Equal(Hex(frame["plaintext"]), FerryCrypto.Open(Hex(frame["sealed"]), key, counter));
            Assert.Throws<FerryException>(() => FerryCrypto.Open(Hex(frame["sealed"]), key, counter + 1));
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
        var dir = Directory.CreateTempSubdirectory("ferry-names-").FullName;
        try
        {
            Assert.Equal("a.txt", FileNames.Unique("a.txt", dir));
            File.WriteAllText(Path.Combine(dir, "a.txt"), "");
            File.WriteAllText(Path.Combine(dir, "a (1).txt"), "");
            Assert.Equal("a (2).txt", FileNames.Unique("a.txt", dir));
            Assert.Equal("", FileNames.Split(".bashrc").Ext);
            Assert.Equal("012 345", FerryCrypto.FormatCode("012345"));
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    /// <summary>Rozgłoszenie z wektorów — to samo czyta wersja na Maca.</summary>
    [Fact]
    public void BeaconMatchesVectors()
    {
        var beacon = V["beacon"]!.AsObject();
        var parsed = Beacon.Parse(System.Text.Encoding.UTF8.GetBytes(beacon["json"]!.GetValue<string>()), "10.0.0.9");
        Assert.NotNull(parsed);
        Assert.Equal(beacon["id"]!.GetValue<string>(), parsed!.Id);
        Assert.Equal(beacon["name"]!.GetValue<string>(), parsed.Name);
        Assert.Equal(beacon["platform"]!.GetValue<string>(), parsed.Platform);
        Assert.Equal(beacon["port"]!.GetValue<int>(), parsed.Port);
        foreach (var rejected in beacon["rejected"]!.AsArray())
            Assert.Null(Beacon.Parse(System.Text.Encoding.UTF8.GetBytes(rejected!.GetValue<string>()), "x"));
        var own = (System.Text.Json.Nodes.JsonObject)System.Text.Json.Nodes.JsonNode.Parse(Beacon.Payload(new LocalIdentity("a", "b"), 1))!;
        var expected = (System.Text.Json.Nodes.JsonObject)System.Text.Json.Nodes.JsonNode.Parse(beacon["json"]!.GetValue<string>())!;
        Assert.Equal(expected.Select(p => p.Key).Order(), own.Select(p => p.Key).Order());
        Assert.Equal(1, own["ferry"]!.GetValue<int>());
    }

    [Fact]
    public void BeaconParsing()
    {
        var beacon = Beacon.Parse(Beacon.Payload(new LocalIdentity("abc", "PC"), 47800), "10.0.0.2");
        Assert.Equal("abc", beacon?.Id);
        Assert.Equal("windows", beacon?.Platform);
        Assert.Equal(47800, beacon?.Port);
        Assert.Null(Beacon.Parse("{\"ferry\":2,\"id\":\"x\",\"port\":1}"u8.ToArray(), "x"));
        Assert.Null(Beacon.Parse("śmieci"u8.ToArray(), "x"));
    }

    [Fact]
    public void LongNameKeepsExtensionAndFitsNtfs()
    {
        var name = string.Concat(Enumerable.Repeat("żółć😀", 50)) + ".txt";
        var clean = FileNames.Sanitize(name);
        Assert.EndsWith(".txt", clean);
        Assert.True(clean.Length <= 255);
        Assert.Equal("krótka nazwa.pdf", FileNames.Sanitize("krótka nazwa.pdf"));
    }
}
