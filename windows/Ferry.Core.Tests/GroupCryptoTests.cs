using System.Text.Json.Nodes;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Wektor testvectors/group.json (CryptoKit na Macu) — zgodność dołączania PIN-em z wersją Swift.</summary>
public class GroupCryptoTests
{
    private static readonly JsonObject V = (JsonObject)JsonNode.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "group.json")))!;

    private static byte[] Hex(string field) => Convert.FromHexString(V[field]!.GetValue<string>());
    private static string Str(string field) => V[field]!.GetValue<string>();

    [Fact]
    public void MatchesMacVector()
    {
        var sid = Hex("sid");
        var generator = GroupCrypto.Generator(Str("pin"), Str("group"), sid)!.Value;
        Assert.Equal(Hex("generatorCompressed"), [2, .. generator.X!]);

        using var client = GroupCrypto.SecretFrom(Hex("clientSecret"));
        using var server = GroupCrypto.SecretFrom(Hex("serverSecret"));
        var clientY = GroupCrypto.Share(client, generator);
        var serverY = GroupCrypto.Share(server, generator);
        Assert.Equal(Hex("clientY"), clientY);
        Assert.Equal(Hex("serverY"), serverY);

        var shared = GroupCrypto.Shared(client, serverY);
        Assert.Equal(Hex("shared"), shared);
        Assert.Equal(shared, GroupCrypto.Shared(server, clientY));

        var isk = GroupCrypto.SessionKey(shared, sid, Hex("clientKey"), Hex("serverKey"), clientY, serverY);
        Assert.Equal(Hex("isk"), isk);
        Assert.Equal(Hex("clientMac"), GroupCrypto.Confirmation(isk, true));
        Assert.Equal(Hex("serverMac"), GroupCrypto.Confirmation(isk, false));
        Assert.True(GroupCrypto.Confirms(Hex("clientMac"), isk, true));
        Assert.False(GroupCrypto.Confirms(Hex("clientMac"), isk, false));
        Assert.Equal(Hex("pairKey"), GroupCrypto.PairKey(isk, sid));
    }

    [Fact]
    public void WrongPinGivesDifferentKey()
    {
        var sid = Hex("sid");
        var good = GroupCrypto.Generator("246810", "g", sid)!.Value;
        var bad = GroupCrypto.Generator("246811", "g", sid)!.Value;
        using var a = GroupCrypto.NewSecret();
        using var b = GroupCrypto.NewSecret();
        var ya = GroupCrypto.Share(a, good);
        var yb = GroupCrypto.Share(b, bad);
        Assert.NotEqual(GroupCrypto.Shared(a, yb), GroupCrypto.Shared(b, ya));
    }

    [Fact]
    public void PinRules()
    {
        Assert.Equal("1234", GroupCrypto.NormalizePin(" 12 34 "));
        Assert.Null(GroupCrypto.NormalizePin("123"));
        Assert.Null(GroupCrypto.NormalizePin("123456789"));
        Assert.Null(GroupCrypto.NormalizePin("12a4"));
        Assert.Matches("^[0-9]{6}$", GroupCrypto.RandomPin());
        Assert.Null(GroupCrypto.Decompress(new byte[32].Select(_ => (byte)0xff).ToArray())); // x ≥ p
    }
}
