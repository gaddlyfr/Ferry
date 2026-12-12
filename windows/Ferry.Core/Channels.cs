using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Ferry.Core;

/// <summary>Połączenie TCP z ramkami „długość u32 BE + treść” (PROTOCOL 2). Limit czasu zamyka połączenie.</summary>
public sealed class FrameChannel : IDisposable
{
    public const int MaxPayload = 1_048_576 + 64;

    private readonly TcpClient _client;
    private readonly NetworkStream _stream;
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private CancellationTokenSource _deadline = new();
    private readonly object _deadlineLock = new();

    public FrameChannel(TcpClient client)
    {
        _client = client;
        _client.NoDelay = true;
        _stream = client.GetStream();
    }

    /// <summary>Adres drugiej strony (bez portu).</summary>
    public string? RemoteHost => (_client.Client.RemoteEndPoint as IPEndPoint)?.Address is { } a
        ? (a.IsIPv4MappedToIPv6 ? a.MapToIPv4() : a).ToString()
        : null;

    public static async Task<FrameChannel> ConnectAsync(string host, int port, TimeSpan? timeout = null)
    {
        var client = new TcpClient();
        using var cts = new CancellationTokenSource(timeout ?? TimeSpan.FromSeconds(5));
        try
        {
            await client.ConnectAsync(host, port, cts.Token);
        }
        catch (Exception e)
        {
            client.Dispose();
            ConnectDiagnostics.Record(host, port, e switch
            {
                SocketException { SocketErrorCode: SocketError.ConnectionRefused } => ConnectFailure.Refused,
                SocketException { SocketErrorCode: SocketError.TimedOut } or OperationCanceledException => ConnectFailure.Timeout,
                SocketException { SocketErrorCode: SocketError.HostUnreachable or SocketError.NetworkUnreachable or SocketError.NetworkDown or SocketError.HostDown or SocketError.AddressNotAvailable } => ConnectFailure.NoRoute,
                _ => ConnectFailure.Other,
            });
            throw new FerryException(FerryError.Unreachable);
        }
        return new FrameChannel(client);
    }

    /// <summary>Po upływie czasu oczekujące operacje kończą się błędem, a połączenie jest zamykane.</summary>
    public void SetTimeout(TimeSpan timeout)
    {
        // Pod zamkiem: dwa wątki naraz (np. podgląd: wysyłanie klatek i odbiór) mogły „zgubić” jeden licznik —
        // nieskasowany, po swoim czasie zamykał zdrowe połączenie.
        var fresh = new CancellationTokenSource();
        CancellationTokenSource old;
        lock (_deadlineLock)
        {
            old = _deadline;
            _deadline = fresh;
        }
        fresh.Token.Register(Dispose);
        fresh.CancelAfter(timeout);
        old.Dispose();
    }

    public async Task SendAsync(byte[] payload)
    {
        if (payload.Length > MaxPayload) throw new FerryException(FerryError.Protocol, "za długa ramka");
        var frame = new byte[payload.Length + 4];
        BinaryPrimitives.WriteUInt32BigEndian(frame, (uint)payload.Length);
        payload.CopyTo(frame, 4);
        await _sendLock.WaitAsync();
        try
        {
            await _stream.WriteAsync(frame);
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException or SocketException or OperationCanceledException)
        {
            throw new FerryException(FerryError.ConnectionClosed);
        }
        finally
        {
            _sendLock.Release();
        }
    }

    public async Task<byte[]> ReceiveAsync()
    {
        try
        {
            var header = new byte[4];
            await _stream.ReadExactlyAsync(header);
            var length = BinaryPrimitives.ReadUInt32BigEndian(header);
            if (length == 0 || length > MaxPayload) throw new FerryException(FerryError.Protocol, "zła długość ramki");
            var payload = new byte[length];
            await _stream.ReadExactlyAsync(payload);
            return payload;
        }
        catch (Exception e) when (e is IOException or EndOfStreamException or ObjectDisposedException or SocketException or OperationCanceledException)
        {
            throw new FerryException(FerryError.ConnectionClosed);
        }
    }

    public void Dispose()
    {
        try { _client.Close(); } catch { /* już zamknięte */ }
    }
}

/// <summary>Odebrana ramka szyfrowana: wiadomość JSON albo kawałek pliku.</summary>
public sealed record Incoming(JsonObject? Message, byte[]? Chunk)
{
    public string? Type => Message?["t"] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;
}

/// <summary>Kanał po uzgodnieniu: AES-256-GCM, osobny klucz i licznik w każdym kierunku (PROTOCOL 3.3).</summary>
public sealed class SecureChannel(FrameChannel channel, byte[] sendKey, byte[] receiveKey) : IDisposable
{
    private ulong _sendCounter;
    private ulong _receiveCounter;
    private readonly object _sealLock = new();
    private readonly SemaphoreSlim _sendOrder = new(1, 1);

    public FrameChannel Frames { get; } = channel;

    public Task SendAsync(JsonObject message) =>
        SendPlainAsync([0x01, .. Encoding.UTF8.GetBytes(message.ToJsonString())]);

    public Task SendChunkAsync(ReadOnlySpan<byte> data) => SendPlainAsync([0x02, .. data]);

    private async Task SendPlainAsync(byte[] plaintext)
    {
        // Licznik i kolejność ramek muszą się zgadzać — szyfrujemy i wysyłamy pod jednym zamkiem.
        await _sendOrder.WaitAsync();
        try
        {
            byte[] sealedData;
            lock (_sealLock) sealedData = FerryCrypto.Seal(plaintext, sendKey, _sendCounter++);
            await Frames.SendAsync(sealedData);
        }
        finally
        {
            _sendOrder.Release();
        }
    }

    public async Task<Incoming> ReceiveAsync()
    {
        var sealedData = await Frames.ReceiveAsync();
        var plaintext = FerryCrypto.Open(sealedData, receiveKey, _receiveCounter);
        _receiveCounter++;
        if (plaintext.Length == 0) throw new FerryException(FerryError.Protocol, "pusta ramka");
        return plaintext[0] switch
        {
            0x01 => new Incoming(ParseJson(plaintext.AsSpan(1)), null),
            0x02 => new Incoming(null, plaintext[1..]),
            _ => throw new FerryException(FerryError.Protocol, "nieznany rodzaj ramki"),
        };
    }

    /// <summary>Czeka na wiadomość danego typu; „error” drugiej strony zamienia na wyjątek.</summary>
    public async Task<JsonObject> ExpectAsync(string type)
    {
        var incoming = await ReceiveAsync();
        var message = incoming.Message ?? throw new FerryException(FerryError.Protocol, $"oczekiwano {type}");
        if (incoming.Type == "error") throw RemoteError(message);
        if (incoming.Type != type) throw new FerryException(FerryError.Protocol, $"oczekiwano {type}");
        return message;
    }

    /// <summary>Jak <see cref="ExpectAsync"/>, ale pomija „wait” (PROTOCOL 8.4) — każde liczy limit czasu od nowa.</summary>
    public async Task<JsonObject> ExpectReplyAsync(string type, TimeSpan timeout)
    {
        while (true)
        {
            Frames.SetTimeout(timeout);
            var incoming = await ReceiveAsync();
            if (incoming.Type == "wait") continue;
            var message = incoming.Message ?? throw new FerryException(FerryError.Protocol, $"oczekiwano {type}");
            if (incoming.Type == "error") throw RemoteError(message);
            if (incoming.Type != type) throw new FerryException(FerryError.Protocol, $"oczekiwano {type}");
            return message;
        }
    }

    public static FerryException RemoteError(JsonObject message) =>
        new(FerryError.Remote, Text(message, "code") ?? "?", Text(message, "message") is { } text && text.Length > 500 ? text[..500] : Text(message, "message"));

    /// <summary>Pole tekstowe albo null (także gdy druga strona przysłała liczbę — bez wyjątku spoza FerryException).</summary>
    private static string? Text(JsonObject message, string key) => message[key] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    public static JsonObject ParseJson(ReadOnlySpan<byte> data)
    {
        try
        {
            return JsonNode.Parse(data) as JsonObject ?? throw new FerryException(FerryError.Protocol, "zły JSON");
        }
        catch (JsonException)
        {
            throw new FerryException(FerryError.Protocol, "zły JSON");
        }
    }

    public void Dispose() => Frames.Dispose();
}
