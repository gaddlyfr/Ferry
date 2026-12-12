using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Ferry.Core;

/// <summary>Plik udostępniony telefonowi do pobrania.</summary>
public sealed record SharedFile(string Id, string Path, string Name, long Size);

/// <summary>
/// Telefon bez aplikacji: mały serwer HTTP w sieci lokalnej. Adres zawiera losowy token (kod QR), bez niego — 404.
/// Telefon wysyła pliki (PUT, surowe bajty) i pobiera udostępnione. Tylko adresy prywatne (LAN, Tailscale).
/// </summary>
public sealed class PhoneServer : IDisposable
{
    public const int DefaultPort = 47802;
    public const long MaxUpload = 8L * 1024 * 1024 * 1024; // 8 GB na plik

    private readonly string _downloads;
    private readonly TcpListener _listener;
    private readonly CancellationTokenSource _stop = new();
    private readonly List<SharedFile> _shared = [];
    private readonly string _page;

    public string Token { get; } = Base64Url(RandomNumberGenerator.GetBytes(12));
    public int Port { get; }
    public DateTime LastActivity { get; private set; } = DateTime.UtcNow;

    /// <summary>Telefon przysłał plik (pełna ścieżka zapisanego pliku).</summary>
    public event Action<string, long>? Received;
    /// <summary>Telefon pobrał udostępniony plik.</summary>
    public event Action<SharedFile>? Downloaded;

    public PhoneServer(string downloads, int preferredPort = DefaultPort, string? deviceName = null)
    {
        _downloads = downloads;
        _page = PhonePage.Html.Replace("{{NAME}}", WebUtility.HtmlEncode(deviceName ?? Environment.MachineName));
        TcpListener? listener = null;
        for (int port = preferredPort; port < preferredPort + 10 || preferredPort == 0; port++)
        {
            try
            {
                listener = new TcpListener(IPAddress.Any, port);
                listener.Start();
                break;
            }
            catch (SocketException)
            {
                listener = null;
                if (preferredPort == 0) throw;
            }
        }
        _listener = listener ?? throw new FerryException(FerryError.Remote, "busy", "Nie udało się otworzyć portu dla telefonu.");
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _ = AcceptLoopAsync();
    }

    public string UrlFor(string host) => $"http://{host}:{Port}/{Token}/";

    public IReadOnlyList<SharedFile> Shared { get { lock (_shared) return _shared.ToList(); } }

    public void Share(IEnumerable<string> paths)
    {
        lock (_shared)
            foreach (var path in paths.Where(File.Exists))
                if (_shared.All(s => s.Path != path))
                    _shared.Add(new SharedFile(Base64Url(RandomNumberGenerator.GetBytes(6)), path, Path.GetFileName(path), new FileInfo(path).Length));
    }

    public void Unshare(string id)
    {
        lock (_shared) _shared.RemoveAll(s => s.Id == id);
    }

    /// <summary>Adresy prywatne: 10/8, 172.16/12, 192.168/16, 100.64/10 (Tailscale), 169.254/16, pętla zwrotna.</summary>
    public static bool IsPrivate(IPAddress address)
    {
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        if (IPAddress.IsLoopback(address)) return true;
        if (address.AddressFamily == AddressFamily.InterNetworkV6) return address.IsIPv6LinkLocal || address.IsIPv6UniqueLocal;
        var b = address.GetAddressBytes();
        return b[0] == 10 || b[0] == 172 && b[1] is >= 16 and <= 31 || b[0] == 192 && b[1] == 168 || b[0] == 100 && b[1] is >= 64 and <= 127
            || b[0] == 169 && b[1] == 254;
    }

    private async Task AcceptLoopAsync()
    {
        while (!_stop.IsCancellationRequested)
        {
            TcpClient client;
            try { client = await _listener.AcceptTcpClientAsync(_stop.Token); }
            catch (Exception) { return; }
            _ = Task.Run(() => HandleAsync(client));
        }
    }

    private async Task HandleAsync(TcpClient client)
    {
        using (client)
        {
            try
            {
                if (client.Client.RemoteEndPoint is not IPEndPoint remote || !IsPrivate(remote.Address)) return;
                var stream = client.GetStream();
                using var header = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                var request = await ReadRequestAsync(stream, header.Token);
                if (request == null) return;
                LastActivity = DateTime.UtcNow;
                await RouteAsync(request, stream);
            }
            catch (Exception)
            {
                // Zerwane połączenie z telefonem — bez komunikatu.
            }
        }
    }

    private sealed record Request(string Method, string Path, Dictionary<string, string> Headers, byte[] Leftover);

    /// <summary>Wiersz żądania i nagłówki (do 16 KB); reszta odczytanych bajtów to początek treści.</summary>
    private static async Task<Request?> ReadRequestAsync(NetworkStream stream, CancellationToken cancel)
    {
        var buffer = new byte[16 * 1024];
        int length = 0, end;
        while ((end = IndexOf(buffer, length, "\r\n\r\n"u8)) < 0)
        {
            if (length == buffer.Length) return null;
            int read = await stream.ReadAsync(buffer.AsMemory(length), cancel);
            if (read == 0) return null;
            length += read;
        }
        var lines = Encoding.UTF8.GetString(buffer, 0, end).Split("\r\n");
        var first = lines[0].Split(' ');
        if (first.Length < 2) return null;
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var line in lines.Skip(1))
        {
            int colon = line.IndexOf(':');
            if (colon > 0) headers[line[..colon].Trim()] = line[(colon + 1)..].Trim();
        }
        return new Request(first[0].ToUpperInvariant(), first[1], headers, buffer[(end + 4)..length]);
    }

    private static int IndexOf(byte[] data, int length, ReadOnlySpan<byte> pattern) => data.AsSpan(0, length).IndexOf(pattern);

    private async Task RouteAsync(Request request, NetworkStream stream)
    {
        var path = request.Path.Split('?')[0];
        var prefix = $"/{Token}/";
        if (!path.StartsWith(prefix, StringComparison.Ordinal))
        {
            await RespondAsync(stream, 404, "text/plain; charset=utf-8", "Nie znaleziono"u8.ToArray());
            return;
        }
        var rest = path[prefix.Length..];
        switch (request.Method, rest)
        {
            case ("GET", ""):
                await RespondAsync(stream, 200, "text/html; charset=utf-8", Encoding.UTF8.GetBytes(_page));
                break;
            case ("GET", "list"):
            {
                var list = Shared.Select(s => new { id = s.Id, name = s.Name, size = s.Size });
                await RespondAsync(stream, 200, "application/json", JsonSerializer.SerializeToUtf8Bytes(list));
                break;
            }
            case ("GET", _) when rest.StartsWith("file/", StringComparison.Ordinal):
                await SendFileAsync(stream, rest["file/".Length..]);
                break;
            case ("PUT", "upload"):
                await ReceiveFileAsync(request, stream);
                break;
            default:
                await RespondAsync(stream, 404, "text/plain; charset=utf-8", "Nie znaleziono"u8.ToArray());
                break;
        }
    }

    private async Task SendFileAsync(NetworkStream stream, string id)
    {
        var file = Shared.FirstOrDefault(s => s.Id == id);
        if (file == null || !File.Exists(file.Path))
        {
            await RespondAsync(stream, 404, "text/plain; charset=utf-8", "Nie ma już tego pliku"u8.ToArray());
            return;
        }
        await using var input = new FileStream(file.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16, true);
        // Tylko drukowalne ASCII w nagłówku (znak nowej linii w nazwie pliku rozbiłby odpowiedź HTTP).
        var ascii = new string(file.Name.Select(c => c is >= ' ' and < (char)127 && c != '"' && c != '\\' ? c : '_').ToArray());
        var head = $"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {input.Length}\r\n" +
                   $"Content-Disposition: attachment; filename=\"{ascii}\"; filename*=UTF-8''{Uri.EscapeDataString(file.Name)}\r\n" +
                   "Cache-Control: no-store\r\nConnection: close\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(head));
        await input.CopyToAsync(stream, 1 << 16);
        LastActivity = DateTime.UtcNow;
        Downloaded?.Invoke(file);
    }

    /// <summary>PUT /token/upload z nagłówkiem X-File-Name (zakodowany jak w URL) i Content-Length; treść = bajty pliku.</summary>
    private async Task ReceiveFileAsync(Request request, NetworkStream stream)
    {
        if (!request.Headers.TryGetValue("Content-Length", out var lengthText) || !long.TryParse(lengthText, out var length) || length < 0 || length > MaxUpload)
        {
            await RespondAsync(stream, 411, "text/plain; charset=utf-8", "Brak rozmiaru albo za duży plik"u8.ToArray());
            return;
        }
        var raw = request.Headers.TryGetValue("X-File-Name", out var encoded) ? Uri.UnescapeDataString(encoded) : "plik";
        // Tylko sama nazwa (bez folderów i „..”), oczyszczona jak przy zwykłym odbiorze.
        var last = raw.Replace('\\', '/').Split('/').LastOrDefault(p => p.Trim('.', ' ').Length > 0) ?? "plik";
        var name = FileNames.Sanitize(last);
        Directory.CreateDirectory(_downloads);
        var part = Path.Combine(_downloads, $".ferry-phone-{Guid.NewGuid():N}.part");
        long received = 0;
        try
        {
            await using (var output = new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16, true))
            {
                var take = (int)Math.Min(request.Leftover.Length, length);
                await output.WriteAsync(request.Leftover.AsMemory(0, take));
                received = take;
                var buffer = new byte[1 << 16];
                while (received < length)
                {
                    using var idle = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                    int read = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, length - received)), idle.Token);
                    if (read == 0) throw new IOException("przerwane");
                    await output.WriteAsync(buffer.AsMemory(0, read));
                    received += read;
                    LastActivity = DateTime.UtcNow;
                }
            }
            string final;
            lock (_downloads) // ta sama nazwa z dwóch wysyłek naraz
            {
                final = Path.Combine(_downloads, FileNames.Unique(name, _downloads));
                File.Move(part, final);
            }
            await RespondAsync(stream, 200, "application/json", JsonSerializer.SerializeToUtf8Bytes(new { name = Path.GetFileName(final) }));
            Received?.Invoke(final, length);
        }
        catch (Exception)
        {
            try { File.Delete(part); } catch { }
            throw;
        }
    }

    private static async Task RespondAsync(NetworkStream stream, int status, string type, byte[] body)
    {
        var reason = status switch { 200 => "OK", 404 => "Not Found", 411 => "Length Required", _ => "Error" };
        var head = $"HTTP/1.1 {status} {reason}\r\nContent-Type: {type}\r\nContent-Length: {body.Length}\r\n" +
                   "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n";
        await stream.WriteAsync(Encoding.ASCII.GetBytes(head));
        await stream.WriteAsync(body);
    }

    private static string Base64Url(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public void Dispose()
    {
        _stop.Cancel();
        _listener.Stop();
    }
}
