using System.Collections.Concurrent;
using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

/// <summary>Źródło odtwarzające nagrany H.264 (testvectors/screen-h264.bin, z kodera Maca).</summary>
public sealed class RecordedScreen : IScreenSource
{
    public readonly List<(bool Key, byte[] Data)> Frames = [];
    private int _index;
    private bool _wantKey = true;
    public int KeyRequests;

    public RecordedScreen()
    {
        var bytes = File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "screen-h264.bin"));
        for (int i = 0; i + 5 <= bytes.Length;)
        {
            int length = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(bytes.AsSpan(i + 1));
            Frames.Add((bytes[i] == 1, bytes.AsSpan(i + 5, length).ToArray()));
            i += 5 + length;
        }
    }

    public bool SupportsH264 => true;

    /// <summary>Jak Windows: klatki dostają numer Order przy kodowaniu, ale wątki kończą w losowej kolejności.</summary>
    public bool Jitter;
    private long _order;

    public void RequestKeyframe()
    {
        Interlocked.Increment(ref KeyRequests);
        lock (Frames) _wantKey = true;
    }

    public async Task<ScreenFrame> CaptureAsync(ScreenSettings settings, ScreenCodec codec = ScreenCodec.Jpeg)
    {
        ScreenFrame frame;
        lock (Frames)
        {
            if (codec == ScreenCodec.Jpeg) return new ScreenFrame("jpeg"u8.ToArray(), 320, 180);
            if (_wantKey)
            {
                while (!Frames[_index % Frames.Count].Key) _index++;
                _wantKey = false;
            }
            var (key, data) = Frames[_index++ % Frames.Count];
            frame = new ScreenFrame(data, 320, 180, Codec: ScreenCodec.H264, IsKey: key, Order: Jitter ? ++_order : 0);
        }
        if (Jitter) await Task.Delay(Random.Shared.Next(0, 25));
        return frame;
    }
}

public sealed class H264Tests : IDisposable
{
    private static int _nextPort = 54800;
    private readonly string _root = Directory.CreateTempSubdirectory("ferry-h264-").FullName;
    private readonly TestHost _hostA = new(), _hostB = new();
    private FerryNode _a = null!, _b = null!;

    private async Task<PairedPeer> Make(IScreenSource source, bool aH264 = true)
    {
        var withH264 = Caps.All.Append(Caps.H264).ToHashSet();
        _a = new FerryNode(new LocalIdentity("aaaa", "PC") { Caps = aH264 ? withH264 : Caps.All }, new PeerStore(Path.Combine(_root, "A")),
            Path.Combine(_root, "A-dl"), _hostA);
        _b = new FerryNode(new LocalIdentity("bbbb", "Mac", "mac") { Caps = withH264 }, new PeerStore(Path.Combine(_root, "B")),
            Path.Combine(_root, "B-dl"), _hostB);
        _hostB.Access = new RemoteAccess(true, false, source, null);
        _a.Start(Interlocked.Add(ref _nextPort, 20), 20);
        _b.Start(_a.Port + 1, 19);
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
    public async Task FramesArriveInOrderWithoutLossAndKeyframeRequestWorks()
    {
        var source = new RecordedScreen();
        var peerB = await Make(source);
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(640, 30, 0.6));
        Assert.Equal(ScreenCodec.H264, screen.Codec);
        var received = new ConcurrentQueue<ScreenFrame>();
        _ = screen.ReceiveFramesAsync(f => { received.Enqueue(f); return Task.CompletedTask; });
        for (int i = 0; i < 200 && received.Count < 20; i++) await Task.Delay(20);
        var frames = received.ToArray();
        Assert.True(frames.Length >= 20);
        Assert.True(frames[0].IsKey, "Zaczyna się od klatki kluczowej");
        // Kolejne klatki dokładnie jak w nagraniu (żadna nie zginęła ani nie zamieniła się miejscami).
        for (int i = 0; i < 20; i++)
        {
            Assert.Equal(ScreenCodec.H264, frames[i].Codec);
            Assert.Equal(source.Frames[i].Data, frames[i].Jpeg);
            Assert.Equal(source.Frames[i].Key, frames[i].IsKey);
        }
        var before = source.KeyRequests;
        await screen.RequestKeyframeAsync();
        for (int i = 0; i < 100 && source.KeyRequests == before; i++) await Task.Delay(20);
        Assert.True(source.KeyRequests > before);
    }

    [Fact]
    public async Task NumberedFramesFromParallelWorkersAreSentInOrder()
    {
        var source = new RecordedScreen { Jitter = true };
        var peerB = await Make(source);
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port, new ScreenSettings(640, 60, 0.6));
        var received = new ConcurrentQueue<ScreenFrame>();
        _ = screen.ReceiveFramesAsync(f => { received.Enqueue(f); return Task.CompletedTask; });
        for (int i = 0; i < 300 && received.Count < 40; i++) await Task.Delay(20);
        var frames = received.ToArray();
        Assert.True(frames.Length >= 40, $"odebrano {frames.Length}");
        // Mimo losowej kolejności kończenia — dokładnie kolejność z kodera (nagranie po kolei, w kółko).
        for (int i = 0; i < 40; i++) Assert.Equal(source.Frames[i % source.Frames.Count].Data, frames[i].Jpeg);
    }

    [Fact]
    public async Task FallsBackToJpegWhenViewerHasNoH264()
    {
        var peerB = await Make(new RecordedScreen(), aH264: false);
        using var screen = await _a.OpenScreenAsync(peerB, "127.0.0.1", _b.Port);
        Assert.Equal(ScreenCodec.Jpeg, screen.Codec);
    }

    [Fact]
    public void QueueDropsToNextKeyframeWhenFull()
    {
        var queue = new FrameQueue();
        ScreenFrame F(bool key, byte n) => new([n], 1, 1, Codec: ScreenCodec.H264, IsKey: key);
        Assert.True(queue.Push(F(true, 1), 3));
        Assert.True(queue.Push(F(false, 2), 3));
        Assert.True(queue.Push(F(false, 3), 3));
        Assert.False(queue.Push(F(false, 4), 3), "Zapchana — wyczyszczona");
        Assert.True(queue.Push(F(false, 5), 3), "Klatka P po wyczyszczeniu odrzucona (bez klatki kluczowej bezużyteczna)");
        Assert.True(queue.Push(F(true, 6), 3));
        Assert.Equal(6, queue.PopAsync(CancellationToken.None).Result.Jpeg[0]);
    }
}
