using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

public sealed class PhoneTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-phone-").FullName;
    private readonly PhoneServer _server;
    private readonly HttpClient _http = new();

    public PhoneTests()
    {
        _server = new PhoneServer(Path.Combine(_root, "dl"), preferredPort: 0, deviceName: "PC <test>");
    }

    public void Dispose()
    {
        _server.Dispose();
        _http.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    private string Url(string rest = "") => _server.UrlFor("127.0.0.1") + rest;

    [Fact]
    public async Task PageNeedsTokenAndEscapesName()
    {
        var page = await _http.GetStringAsync(Url());
        Assert.Contains("PC &lt;test&gt;", page);
        var wrong = await _http.GetAsync($"http://127.0.0.1:{_server.Port}/zly-token/");
        Assert.Equal(HttpStatusCode.NotFound, wrong.StatusCode);
        var root = await _http.GetAsync($"http://127.0.0.1:{_server.Port}/");
        Assert.Equal(HttpStatusCode.NotFound, root.StatusCode);
    }

    [Fact]
    public async Task UploadSavesFileWithSafeUniqueName()
    {
        var received = new List<string>();
        _server.Received += (path, _) => { lock (received) received.Add(path); };
        var data = new byte[300_000];
        Random.Shared.NextBytes(data);
        for (int i = 0; i < 2; i++)
        {
            using var content = new ByteArrayContent(data);
            var request = new HttpRequestMessage(HttpMethod.Put, Url("upload")) { Content = content };
            request.Headers.Add("X-File-Name", Uri.EscapeDataString("../Zdjęcie: 1.jpg"));
            var response = await _http.SendAsync(request);
            Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        }
        var files = Directory.GetFiles(Path.Combine(_root, "dl")).Select(Path.GetFileName).Order().ToList();
        Assert.Equal(["Zdjęcie 1 (1).jpg", "Zdjęcie 1.jpg"], files);
        Assert.Equal(data, File.ReadAllBytes(Path.Combine(_root, "dl", "Zdjęcie 1.jpg")));
        Assert.Equal(2, received.Count);
    }

    [Fact]
    public async Task SharedFilesAreListedAndDownloadable()
    {
        var path = Path.Combine(_root, "raport ż.pdf");
        File.WriteAllText(path, "treść");
        _server.Share([path]);
        var list = JsonDocument.Parse(await _http.GetStringAsync(Url("list"))).RootElement;
        Assert.Equal("raport ż.pdf", list[0].GetProperty("name").GetString());
        var id = list[0].GetProperty("id").GetString();
        var response = await _http.GetAsync(Url($"file/{id}"));
        Assert.Equal("treść", await response.Content.ReadAsStringAsync());
        Assert.Equal("raport ż.pdf", response.Content.Headers.ContentDisposition?.FileNameStar);
        _server.Unshare(id!);
        Assert.Equal(HttpStatusCode.NotFound, (await _http.GetAsync(Url($"file/{id}"))).StatusCode);
    }

    [Theory]
    [InlineData("192.168.1.10", true)]
    [InlineData("10.0.0.5", true)]
    [InlineData("100.101.7.12", true)]
    [InlineData("172.20.1.1", true)]
    [InlineData("8.8.8.8", false)]
    [InlineData("172.32.0.1", false)]
    public void OnlyPrivateAddresses(string address, bool expected) => Assert.Equal(expected, PhoneServer.IsPrivate(IPAddress.Parse(address)));
}
