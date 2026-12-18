using System.Collections.Concurrent;
using System.Text.Json.Nodes;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

public sealed class FakeScreen : IScreenSource, IInputSink
{
    private int _frames;
    private double _x;
    private Action<double>? _leave;
    public readonly ConcurrentQueue<InputEvent> Events = new();
    public (ScreenEdge Edge, double Position)? Shared;
    public volatile bool Ended;

    public ScreenSettings? Last;
    public IReadOnlyList<DisplayInfo> Displays { get; set; } = [];

    public Task<ScreenFrame> CaptureAsync(ScreenSettings settings, ScreenCodec codec = ScreenCodec.Jpeg) =>
        Task.FromResult(new ScreenFrame(System.Text.Encoding.UTF8.GetBytes($"klatka {Interlocked.Increment(ref _frames)}"), Math.Min((Last = settings).MaxWidth, 800), 500));

    public void Apply(InputEvent e, PairedPeer from)
    {
        Events.Enqueue(e);
        if (e.Kind == InputKind.Relative)
        {
            _x += e.X;
            if (_x < -100 && _leave is { } leave) { _leave = null; leave(0.25); }
        }
    }

    public int? SharedDisplay { get; private set; }

    public void BeginShared(ScreenEdge edge, double position, int? display, PairedPeer from, Action<double> onLeave)
    {
        Shared = (edge, position);
        SharedDisplay = display;
        _leave = onLeave;
    }

    public void EndShared() => Ended = true;

    public readonly ConcurrentQueue<(string Batch, IReadOnlyList<string> Names)> Drags = new();
    public void Drag(string batch, IReadOnlyList<string> names) => Drags.Enqueue((batch, names));
}

public sealed class RemoteTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-remote-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private readonly FakeScreen _screen = new();
    private FerryNode _a = null!, _b = null!;

    private async Task<PairedPeer> Make(bool view = true, bool control = true)
    {
        _a = new FerryNode(new LocalIdentity("aaaa", "PC"), new PeerStore(Path.Combine(_root, "A")), Path.Combine(_root, "A-dl"), _hostA);
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac", "mac"), new PeerStore(Path.Combine(_root, "B")), Path.Combine(_root, "B-dl"), _hostB);
        _hostB.Access = new RemoteAccess(view, control, _screen, _screen);
        _a.Start(0, 1);
        _b.Start(0, 1);
        var peer = await _a.PairAsync("127.0.0.1", _b.Port);
        for (int i = 0; i < 100 && _b.Store.Get("aaaa") == null; i++) await Task.Delay(20);
        return peer;
    }

    public void Dispose()
    {
        _a?.Dispose();
        _b?.Dispose();
        try { Directory.Delete(_root, true); } catch { }
    }

    [Fact]
    public async Task DraggedFilesGoToDragFolderAndAreAnnounced()
    {
        var peerB = await Make();
        var received = new ConcurrentQueue<(string Batch, IReadOnlyList<string> Paths)>();
        _b.DragReceived += (batch, paths) => received.Enqueue((batch, paths));
        using var shared = await _a.OpenSharedAsync(peerB, "127.0.0.1", _b.Port, ScreenEdge.Left, 0.5);
        Assert.True(shared.CanDrag);
        var batch = Guid.NewGuid().ToString("N");
        await shared.SendDragAsync(batch, ["zdjecie.png"]);
        var file = Path.Combine(_root, "zdjecie.png");
        File.WriteAllBytes(file, [1, 2, 3]);
        await _a.SendFilesAsync([file], peerB, "127.0.0.1", _b.Port, dragBatch: batch);
        for (int i = 0; i < 100 && (received.IsEmpty || _screen.Drags.IsEmpty); i++) await Task.Delay(20);
        Assert.Equal((batch, "zdjecie.png"), (_screen.Drags.Single().Batch, _screen.Drags.Single().Names.Single()));
        var (gotBatch, paths) = received.Single();
        Assert.Equal(batch, gotBatch);
        Assert.Equal(Path.Combine(FerryNode.DragRoot, batch, "zdjecie.png"), paths.Single());
        Assert.Equal([1, 2, 3], File.ReadAllBytes(paths.Single()));
        Assert.False(File.Exists(Path.Combine(_root, "B-dl", "zdjecie.png"))); // nie do Pobranych
        Assert.Null(FerryNode.DragFolder("../zle"));
        Directory.Delete(Path.Combine(FerryNode.DragRoot, batch), true);
    }

    [Fact]
    public async Task DisplayListAndSwitchingDisplays()
    {
        _screen.Displays = [new DisplayInfo(0, "Główny", 2560, 1440, true), new DisplayInfo(1, "Boczny", 1920, 1080, false)];
        var peerB = await Make();
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(640, 30, 0.5, Display: 1));
        Assert.Equal(["Główny", "Boczny"], screen.Displays.Select(d => d.Name));
        Assert.Equal(1, screen.Display);
        Assert.Equal(1, _screen.Last?.Display);
        _ = screen.ReceiveFramesAsync(_ => Task.CompletedTask);
        await screen.ConfigureAsync(new ScreenSettings(640, 30, 0.5, Display: 0));
        for (int i = 0; i < 100 && _screen.Last?.Display != 0; i++) await Task.Delay(20);
        Assert.Equal(0, _screen.Last?.Display);
    }

    [Fact]
    public async Task MissingDisplayFallsBackToMain()
    {
        _screen.Displays = [new DisplayInfo(0, "Główny", 2560, 1440, true)];
        var peerB = await Make();
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(640, 30, 0.5, Display: 3));
        Assert.Equal(0, screen.Display);
        Assert.Equal(0, _screen.Last?.Display);
    }

    [Fact]
    public async Task ViewAndControl()
    {
        var peerB = await Make();
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(640, 30, 0.5), control: true);
        Assert.True(screen.Control);
        Assert.Equal(640, screen.Width);
        var frames = new ConcurrentQueue<ScreenFrame>();
        _ = screen.ReceiveFramesAsync(f => { frames.Enqueue(f); return Task.CompletedTask; });
        await screen.SendAsync(InputEvent.Move(0.5, 0.25));
        await screen.SendAsync(InputEvent.Press(0, true));
        await screen.SendAsync(InputEvent.Key("KeyA", true));
        for (int i = 0; i < 150 && (frames.Count < 3 || _screen.Events.Count < 3); i++) await Task.Delay(20);
        Assert.True(frames.Count >= 3);
        Assert.StartsWith("klatka ", System.Text.Encoding.UTF8.GetString(frames.First().Jpeg));
        Assert.Equal([InputEvent.Move(0.5, 0.25), InputEvent.Press(0, true), InputEvent.Key("KeyA", true)], _screen.Events.ToArray());
        Assert.Contains((RemoteKind.Screen, true), _hostB.Sessions);
    }

    [Fact]
    public async Task SettingsFpsAndLiveConfig()
    {
        var peerB = await Make();
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(1280, 30, 0.8));
        Assert.True(screen.CanConfigure);
        Assert.Equal(new ScreenSettings(1280, 30, 0.8), _screen.Last);
        int frames = 0;
        _ = screen.ReceiveFramesAsync(_ => { Interlocked.Increment(ref frames); return Task.CompletedTask; });
        await Task.Delay(1000);
        Assert.True(frames > 20, $"30 kl./s zamiast dawnych 15 — było {frames}");
        await screen.ConfigureAsync(new ScreenSettings(640, 5, 0.3));
        for (int i = 0; i < 100 && _screen.Last?.MaxWidth != 640; i++) await Task.Delay(20);
        Assert.Equal(new ScreenSettings(640, 5, 0.3), _screen.Last);
        int before = frames;
        await Task.Delay(1000);
        Assert.True(frames - before <= 7, $"po zmianie na 5 kl./s — było {frames - before}");
    }

    [Fact]
    public void SettingsClampAndLegacyDefaults()
    {
        Assert.Equal(new ScreenSettings(3840, 60, 0.95),
            ScreenSettings.From(new JsonObject { ["maxWidth"] = 99999, ["fps"] = 500, ["quality"] = 2 }, ScreenSettings.Legacy));
        Assert.Equal(new ScreenSettings(800, 15, 0.6), ScreenSettings.From(new JsonObject { ["maxWidth"] = 800 }, ScreenSettings.Legacy));
    }

    [Fact]
    public async Task ViewOnlyIgnoresInput()
    {
        var peerB = await Make(control: false);
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, control: true);
        Assert.False(screen.Control);
        await screen.Channel.SendAsync(InputEvent.Key("KeyQ", true).ToJson());
        await Task.Delay(200);
        Assert.Empty(_screen.Events);
    }

    [Fact]
    public async Task ViewDisabled()
    {
        var peerB = await Make(view: false, control: false);
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port));
        Assert.Equal("disabled", e.Code);
    }

    [Fact]
    public async Task SharedMouseCarriesDisplay()
    {
        var peerB = await Make();
        using var shared = await _a.OpenSharedAsync(peerB, "127.0.0.1", _b.Port, ScreenEdge.Right, 0.5, display: 1);
        for (int i = 0; i < 100 && _screen.Shared == null; i++) await Task.Delay(20);
        Assert.Equal(ScreenEdge.Right, _screen.Shared?.Edge);
        Assert.Equal(1, _screen.SharedDisplay);
    }

    [Fact]
    public async Task SharedRefusedWhileServerControlsUs()
    {
        var peerB = await Make();
        _hostB.Access = _hostB.Access! with { SharedBusy = true };
        var e = await Assert.ThrowsAsync<FerryException>(() => _a.OpenSharedAsync(peerB, "127.0.0.1", _b.Port, ScreenEdge.Left, 0.5));
        Assert.Equal("kvm-busy", e.Code);
        Assert.Null(_screen.Shared);
    }

    [Fact]
    public async Task SharedMouseEnterAndLeave()
    {
        var peerB = await Make();
        using var shared = await _a.OpenSharedAsync(peerB, "127.0.0.1", _b.Port, ScreenEdge.Left, 0.4);
        for (int i = 0; i < 100 && _screen.Shared == null; i++) await Task.Delay(20);
        Assert.Equal(ScreenEdge.Left, _screen.Shared?.Edge);
        var leave = shared.WaitForLeaveAsync();
        await shared.SendAsync(InputEvent.Rel(30, 0));
        await shared.SendAsync(InputEvent.Rel(-200, 5));
        Assert.Equal(0.25, (await leave)!.Value, 3);
    }

    [Fact]
    public void InputEventRoundTripAndKeyMapCoversVectors()
    {
        foreach (var e in new[] { InputEvent.Move(0.1, 0.9), InputEvent.Rel(-3, 4), InputEvent.Press(2, false), InputEvent.Scroll(0, -3), InputEvent.Key("Digit7", true) })
            Assert.Equal(e, InputEvent.Parse((JsonObject)JsonNode.Parse(e.ToJson().ToJsonString())!));
        Assert.Equal(InputEvent.Move(1, 0), InputEvent.Parse(new JsonObject { ["k"] = "move", ["x"] = 7, ["y"] = -1 }));
        var vectors = (JsonObject)JsonNode.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "v1.json")))!;
        var codes = vectors["keyCodes"]!.AsArray().Select(c => c!.GetValue<string>()).ToList();
        Assert.Empty(codes.Except(KeyMap.WindowsByCode.Keys));
        foreach (var code in codes)
            Assert.Equal(code, KeyMap.CodeForWindows(KeyMap.WindowsByCode[code], code == "NumpadEnter" || KeyMap.IsExtended(code)));
    }

    [Fact]
    public void SideButtonsPingAndExtraKeys()
    {
        // Boczne przyciski 3/4 (Mac 2.3), dalsze numery pomijane; ping to input bez zdarzenia.
        static InputEvent? Parse(string json) => InputEvent.Parse((JsonObject)JsonNode.Parse(json)!);
        Assert.Equal(InputEvent.Press(3, true), Parse("""{"t":"input","k":"button","b":3,"down":true}"""));
        Assert.Equal(InputEvent.Press(4, false), Parse("""{"t":"input","k":"button","b":4,"down":false}"""));
        Assert.Null(Parse("""{"t":"input","k":"button","b":5,"down":true}"""));
        Assert.Null(InputEvent.Parse(InputEvent.Ping()));
        foreach (var code in new[] { "F13", "F20", "Insert", "NumLock", "PrintScreen", "AudioVolumeUp", "MediaPlayPause" })
            Assert.Equal(code, KeyMap.CodeForWindows(KeyMap.WindowsByCode[code], KeyMap.IsExtended(code)));
    }
}
