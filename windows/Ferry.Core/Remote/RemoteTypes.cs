using System.Text.Json.Nodes;

namespace Ferry.Core;

public enum InputKind { Move, Relative, Button, Scroll, Key }

/// <summary>Zdarzenie myszy albo klawiatury (PROTOCOL 6.4, 6.5).</summary>
public sealed record InputEvent(InputKind Kind, double X = 0, double Y = 0, int Button = 0, bool Down = false, string Code = "")
{
    public static InputEvent Move(double x, double y) => new(InputKind.Move, x, y);
    public static InputEvent Rel(double dx, double dy) => new(InputKind.Relative, dx, dy);
    public static InputEvent Press(int button, bool down) => new(InputKind.Button, Button: button, Down: down);
    public static InputEvent Scroll(double dx, double dy) => new(InputKind.Scroll, dx, dy);
    public static InputEvent Key(string code, bool down) => new(InputKind.Key, Code: code, Down: down);

    /// <summary>Podtrzymanie sesji wspólnej myszy (PROTOCOL 6.5): input z nieznanym rodzajem — każda wersja go pomija.</summary>
    public static JsonObject Ping() => new() { ["t"] = "input", ["k"] = "ping" };

    public JsonObject ToJson() => Kind switch
    {
        InputKind.Move => new() { ["t"] = "input", ["k"] = "move", ["x"] = X, ["y"] = Y },
        InputKind.Relative => new() { ["t"] = "input", ["k"] = "rel", ["dx"] = X, ["dy"] = Y },
        InputKind.Button => new() { ["t"] = "input", ["k"] = "button", ["b"] = Button, ["down"] = Down },
        InputKind.Scroll => new() { ["t"] = "input", ["k"] = "scroll", ["dx"] = X, ["dy"] = Y },
        _ => new() { ["t"] = "input", ["k"] = "key", ["code"] = Code, ["down"] = Down },
    };

    public static InputEvent? Parse(JsonObject json)
    {
        static double? Num(JsonObject j, string k) => FerryNode.Double(j, k);
        static bool? Bool(JsonObject j, string k) => j[k] is JsonValue v && v.TryGetValue<bool>(out var b) ? b : null;
        switch (FerryNode.Str(json, "k"))
        {
            case "move":
                return Num(json, "x") is { } x && Num(json, "y") is { } y ? Move(Math.Clamp(x, 0, 1), Math.Clamp(y, 0, 1)) : null;
            case "rel":
                return Num(json, "dx") is { } dx && Num(json, "dy") is { } dy ? Rel(Math.Clamp(dx, -2000, 2000), Math.Clamp(dy, -2000, 2000)) : null;
            case "button":
                var b = FerryNode.Long(json, "b");
                // 3 i 4 — boczne „wstecz” / „dalej” (od Mac 2.3, Windows 2.3.3).
                return b is >= 0 and <= 4 && Bool(json, "down") is { } down ? Press((int)b, down) : null;
            case "scroll":
                return Scroll(Math.Clamp(Num(json, "dx") ?? 0, -50, 50), Math.Clamp(Num(json, "dy") ?? 0, -50, 50));
            case "key":
                var code = FerryNode.Str(json, "code");
                return code is { Length: <= 32 } && Bool(json, "down") is { } kd ? Key(code, kd) : null;
            default:
                return null;
        }
    }
}

public enum ScreenEdge { Left, Right, Top, Bottom }

public static class ScreenEdges
{
    public static string Name(this ScreenEdge edge) => edge.ToString().ToLowerInvariant();
    public static ScreenEdge? Parse(string? text) => text switch
    {
        "left" => ScreenEdge.Left, "right" => ScreenEdge.Right, "top" => ScreenEdge.Top, "bottom" => ScreenEdge.Bottom, _ => null,
    };
    public static ScreenEdge Opposite(this ScreenEdge edge) => edge switch
    {
        ScreenEdge.Left => ScreenEdge.Right, ScreenEdge.Right => ScreenEdge.Left, ScreenEdge.Top => ScreenEdge.Bottom, _ => ScreenEdge.Top,
    };
}

public enum ScreenCodec { Jpeg, H264 }

/// <summary>Klatka ekranu (JPEG albo H.264 Annex B). IsRepeat — obraz się nie zmienił (nie trzeba wysyłać).</summary>
/// <param name="Order">H.264: numer kolejny z kodera (1, 2, 3…), gdy klatki kodują równoległe wątki — wysyłka w tej kolejności; 0 = bez numeru.</param>
public sealed record ScreenFrame(byte[] Jpeg, int Width, int Height, bool IsRepeat = false, ScreenCodec Codec = ScreenCodec.Jpeg, bool IsKey = true, long Order = 0);

/// <summary>Kolejka klatek H.264: nic nie ginie (klatki P zależą od poprzednich); przy zapchaniu — czyszczenie i klatka kluczowa.</summary>
public sealed class FrameQueue
{
    private readonly Queue<ScreenFrame> _frames = new();
    private readonly SemaphoreSlim _available = new(0);
    private bool _dropUntilKey;

    /// <summary>false = kolejka była zapchana i została wyczyszczona (trzeba wymusić klatkę kluczową).</summary>
    public bool Push(ScreenFrame frame, int limit)
    {
        bool ok = true;
        lock (_frames)
        {
            if (_frames.Count >= limit)
            {
                while (_frames.Count > 0) { _frames.Dequeue(); _available.Wait(0); }
                ok = false;
            }
            if (!ok || (_frames.Count == 0 && _dropUntilKey))
            {
                _dropUntilKey = !frame.IsKey;
                if (!frame.IsKey) return ok;
            }
            _frames.Enqueue(frame);
        }
        _available.Release();
        return ok;
    }

    public async Task<ScreenFrame> PopAsync(CancellationToken cancel)
    {
        while (true)
        {
            await _available.WaitAsync(cancel);
            lock (_frames) if (_frames.Count > 0) return _frames.Dequeue();
        }
    }
}

/// <summary>Ostatnia gotowa klatka: przechwytywanie i wysyłanie działają równolegle, wysyłana jest zawsze najnowsza.</summary>
public sealed class FrameSlot
{
    private readonly object _lock = new();
    private ScreenFrame? _frame;
    private int _sequence;
    private TaskCompletionSource _changed = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public void Put(ScreenFrame frame)
    {
        TaskCompletionSource changed;
        lock (_lock)
        {
            _frame = frame;
            _sequence++;
            changed = _changed;
            _changed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        changed.TrySetResult();
    }

    /// <summary>Najnowsza klatka nowsza niż after; gdy przez heartbeat nic nowego — ostatnia ponownie.</summary>
    public async Task<(ScreenFrame Frame, int Sequence)?> NextAsync(int after, TimeSpan heartbeat, CancellationToken cancel)
    {
        Task changed;
        lock (_lock)
        {
            if (_sequence > after && _frame != null) return (_frame, _sequence);
            changed = _changed.Task;
        }
        await Task.WhenAny(changed, Task.Delay(heartbeat, cancel));
        cancel.ThrowIfCancellationRequested();
        lock (_lock) return _frame == null ? null : (_frame, _sequence);
    }
}

/// <summary>Dokładny zegar systemowy na Windows (1 ms zamiast 15,6 ms) na czas podglądu — inaczej pauzy między klatkami się wydłużają.</summary>
public sealed class HighResolutionTimer : IDisposable
{
    [System.Runtime.InteropServices.DllImport("winmm.dll")] private static extern uint timeBeginPeriod(uint period);
    [System.Runtime.InteropServices.DllImport("winmm.dll")] private static extern uint timeEndPeriod(uint period);
    private readonly bool _active;

    public HighResolutionTimer()
    {
        if (!OperatingSystem.IsWindows()) return;
        try { _active = timeBeginPeriod(1) == 0; } catch (Exception) { /* brak winmm */ }
    }

    public void Dispose()
    {
        if (_active) timeEndPeriod(1);
    }
}

/// <summary>Ustawienia podglądu: szerokość, klatki na sekundę i jakość JPEG (PROTOCOL 6.4).</summary>
public sealed record ScreenSettings(int MaxWidth = 1920, int Fps = 30, double Quality = 0.6, int Display = 0)
{
    /// <summary>Dla starszych klientów (1.1.0 nie wysyłały fps ani jakości).</summary>
    public static readonly ScreenSettings Legacy = new(1600, 15, 0.6);

    public ScreenSettings Clamped => new(Math.Clamp(MaxWidth, 320, 3840), Math.Clamp(Fps, 1, 60), Math.Clamp(Quality, 0.2, 0.95), Math.Clamp(Display, 0, 15));

    public void WriteTo(JsonObject json)
    {
        json["maxWidth"] = MaxWidth;
        json["fps"] = Fps;
        json["quality"] = Quality;
        json["display"] = Display; // PROTOCOL 7.3 — starsze wersje pomijają nieznane pole i pokazują ekran główny
    }

    /// <summary>Pola z wiadomości; brakujące — z <paramref name="baseSettings"/>.</summary>
    public static ScreenSettings From(JsonObject json, ScreenSettings baseSettings) => new ScreenSettings(
        FerryNode.Double(json, "maxWidth") is { } w ? (int)w : baseSettings.MaxWidth,
        FerryNode.Double(json, "fps") is { } f ? (int)f : baseSettings.Fps,
        FerryNode.Double(json, "quality") ?? baseSettings.Quality,
        FerryNode.Double(json, "display") is { } d ? (int)d : baseSettings.Display).Clamped;
}

/// <summary>Źródło klatek (Windows: kopia ekranu; testy: obrazek testowy).</summary>
public interface IScreenSource
{
    Task<ScreenFrame> CaptureAsync(ScreenSettings settings, ScreenCodec codec = ScreenCodec.Jpeg);
    bool SupportsH264 => false;
    /// <summary>Następna klatka H.264 ma być kluczowa.</summary>
    void RequestKeyframe() { }
    /// <summary>Ekrany do wyboru (PROTOCOL 7.3); pusta lista = tylko główny.</summary>
    IReadOnlyList<DisplayInfo> Displays => [];
}

/// <summary>Wykonuje zdarzenia z drugiego komputera (Windows: SendInput).</summary>
public interface IInputSink
{
    void Apply(InputEvent e, PairedPeer from);
    /// <summary>Wspólna mysz: kursor wjeżdża przez <paramref name="edge"/>; onLeave — wyjechał z powrotem (pozycja 0…1).</summary>
    void BeginShared(ScreenEdge edge, double position, int? display, PairedPeer from, Action<double> onLeave);
    void EndShared();
    /// <summary>Wspólna mysz: kursor wjechał z przeciąganymi plikami (PROTOCOL 7.5) — przycisk jest wciśnięty, pliki w drodze.</summary>
    void Drag(string batch, IReadOnlyList<string> names) { }
    /// <summary>Koniec sesji sterowania: puszcza przyciski i klawisze, które zostały wciśnięte.</summary>
    void ReleaseAll() { }
}

/// <summary>Co wolno drugiemu komputerowi na tym (ustawienia „Zezwalaj na…”).</summary>
public sealed record RemoteAccess(bool View, bool Control, IScreenSource? Source, IInputSink? Sink)
{
    /// <summary>Ten komputer sam steruje teraz wspólną myszą — cudzej nie przyjmuje (kvm-busy).</summary>
    public bool SharedBusy { get; init; }
}

public enum RemoteKind { Screen, Shared }

/// <summary>Kody klawiszy W3C ↔ kody wirtualne Windows (VK). Lista kodów: testvectors/v1.json → keyCodes.</summary>
public static class KeyMap
{
    public static readonly IReadOnlyDictionary<string, ushort> WindowsByCode = Build();

    private static Dictionary<string, ushort> Build()
    {
        var map = new Dictionary<string, ushort>();
        for (char c = 'A'; c <= 'Z'; c++) map[$"Key{c}"] = c;
        for (int i = 0; i <= 9; i++) { map[$"Digit{i}"] = (ushort)('0' + i); map[$"Numpad{i}"] = (ushort)(0x60 + i); }
        for (int i = 1; i <= 12; i++) map[$"F{i}"] = (ushort)(0x6F + i);
        foreach (var (code, vk) in new (string, ushort)[]
        {
            ("Enter", 0x0D), ("Escape", 0x1B), ("Backspace", 0x08), ("Tab", 0x09), ("Space", 0x20), ("Minus", 0xBD), ("Equal", 0xBB),
            ("BracketLeft", 0xDB), ("BracketRight", 0xDD), ("Backslash", 0xDC), ("Semicolon", 0xBA), ("Quote", 0xDE), ("Backquote", 0xC0),
            ("Comma", 0xBC), ("Period", 0xBE), ("Slash", 0xBF), ("CapsLock", 0x14), ("ShiftLeft", 0xA0), ("ShiftRight", 0xA1),
            ("ControlLeft", 0xA2), ("ControlRight", 0xA3), ("AltLeft", 0xA4), ("AltRight", 0xA5), ("MetaLeft", 0x5B), ("MetaRight", 0x5C),
            ("ArrowUp", 0x26), ("ArrowDown", 0x28), ("ArrowLeft", 0x25), ("ArrowRight", 0x27), ("Home", 0x24), ("End", 0x23),
            ("PageUp", 0x21), ("PageDown", 0x22), ("Delete", 0x2E), ("IntlBackslash", 0xE2), ("NumpadDecimal", 0x6E),
            ("NumpadEnter", 0x0D), ("NumpadAdd", 0x6B), ("NumpadSubtract", 0x6D), ("NumpadMultiply", 0x6A), ("NumpadDivide", 0x6F),
            // Od 2.3 (poza wspólną listą testvectors — starsze wersje je pomijają).
            ("Insert", 0x2D), ("NumLock", 0x90), ("ContextMenu", 0x5D), ("PrintScreen", 0x2C), ("ScrollLock", 0x91), ("Pause", 0x13),
            ("AudioVolumeUp", 0xAF), ("AudioVolumeDown", 0xAE), ("AudioVolumeMute", 0xAD), ("MediaPlayPause", 0xB3),
            ("MediaTrackNext", 0xB0), ("MediaTrackPrevious", 0xB1),
        }) map[code] = vk;
        for (int i = 13; i <= 20; i++) map[$"F{i}"] = (ushort)(0x6F + i);
        return map;
    }

    /// <summary>VK → kod (Enter z klawiatury numerycznej rozpoznawany po fladze „extended”).</summary>
    public static string? CodeForWindows(ushort vk, bool extended)
    {
        if (vk == 0x0D) return extended ? "NumpadEnter" : "Enter";
        // Ogólne VK modyfikatorów (bez strony) → lewa wersja.
        if (vk == 0x10) return "ShiftLeft";
        if (vk == 0x11) return extended ? "ControlRight" : "ControlLeft";
        if (vk == 0x12) return extended ? "AltRight" : "AltLeft";
        foreach (var (code, value) in WindowsByCode) if (value == vk && code != "NumpadEnter") return code;
        return null;
    }

    /// <summary>Klawisze, które w SendInput potrzebują flagi KEYEVENTF_EXTENDEDKEY.</summary>
    public static bool IsExtended(string code) => code is "ArrowUp" or "ArrowDown" or "ArrowLeft" or "ArrowRight" or "Home" or "End"
        or "PageUp" or "PageDown" or "Delete" or "ControlRight" or "AltRight" or "MetaLeft" or "MetaRight" or "NumpadEnter" or "NumpadDivide"
        or "Insert" or "NumLock" or "ContextMenu" or "PrintScreen" or "AudioVolumeUp" or "AudioVolumeDown" or "AudioVolumeMute"
        or "MediaPlayPause" or "MediaTrackNext" or "MediaTrackPrevious";

    public static readonly IReadOnlySet<string> Modifiers = new HashSet<string>
        { "ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "MetaLeft", "MetaRight", "CapsLock" };

    /// <summary>Ctrl ↔ Win/⌘ (z Maca ⌘C ma na Windows działać jak Ctrl+C i odwrotnie).</summary>
    public static string Swapped(string code) => code switch
    {
        "ControlLeft" => "MetaLeft", "ControlRight" => "MetaRight", "MetaLeft" => "ControlLeft", "MetaRight" => "ControlRight", _ => code,
    };
}

/// <summary>Ekran do wyboru w podglądzie (PROTOCOL 7.3). Id = numer przekazywany w <see cref="ScreenSettings.Display"/>.</summary>
public sealed record DisplayInfo(int Id, string Name, int Width, int Height, bool Main)
{
    /// <summary>Położenie i rozmiar w układzie pulpitu (Windows — piksele, Mac — punkty; PROTOCOL 7.3). null = starsza wersja.</summary>
    public Box? Frame { get; init; }

    public JsonObject ToJson()
    {
        var json = new JsonObject { ["id"] = Id, ["name"] = Name, ["w"] = Width, ["h"] = Height, ["main"] = Main };
        if (Frame is { } f) json["frame"] = new JsonArray(f.X, f.Y, f.W, f.H);
        return json;
    }

    private static Box? ParseFrame(JsonNode? node)
    {
        if (node is not JsonArray { Count: 4 } a) return null;
        var v = new int[4];
        for (int i = 0; i < 4; i++)
        {
            if (a[i] is not JsonValue value || !value.TryGetValue<int>(out v[i]) || Math.Abs(v[i]) > 1_000_000) return null;
        }
        return v[2] > 0 && v[3] > 0 ? new Box(v[0], v[1], v[2], v[3]) : null;
    }

    public static List<DisplayInfo> ParseList(JsonObject json)
    {
        var list = new List<DisplayInfo>();
        if (json["list"] is not JsonArray array) return list;
        foreach (var item in array.OfType<JsonObject>())
        {
            var id = FerryNode.Long(item, "id");
            if (id is < 0 or > 15) continue;
            list.Add(new DisplayInfo((int)id, FerryNode.Str(item, "name") ?? $"Ekran {id + 1}", (int)Math.Max(0, FerryNode.Long(item, "w")),
                (int)Math.Max(0, FerryNode.Long(item, "h")), item["main"] is JsonValue m && m.TryGetValue<bool>(out var main) && main)
            { Frame = ParseFrame(item["frame"]) });
        }
        return list;
    }
}
