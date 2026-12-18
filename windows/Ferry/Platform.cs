using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.Json;
using Ferry.Core;
using Microsoft.Win32;

namespace Ferry;

/// <summary>Ustawienia w %APPDATA%\Ferry\settings.json.</summary>
public sealed class Settings
{
    public string DeviceId { get; set; } = Guid.NewGuid().ToString().ToLowerInvariant();
    public string DeviceName { get; set; } = Environment.MachineName;
    public bool ClipboardSync { get; set; } = true;
    /// <summary>Pliki skopiowane w Eksploratorze też przez wspólny schowek (PROTOCOL 7.7, do 100 MB).</summary>
    public bool ClipboardFiles { get; set; } = true;
    /// <summary>Historia schowka zapisywana na dysku (tylko tekst) — domyślnie wyłączone (prywatność).</summary>
    public bool KeepClipHistory { get; set; }
    public bool ReceiveFiles { get; set; } = true;
    public bool OpenFolderAfterReceive { get; set; }
    public bool CheckUpdates { get; set; } = true;
    /// <summary>Instaluj aktualizacje samodzielnie (pobranie w tle, ponowne uruchomienie na sekundę).</summary>
    public bool AutoInstallUpdates { get; set; } = true;
    /// <summary>Do 1.7: jedno urządzenie i cały folder Ferry Sync — przy starcie przenoszone do <see cref="SyncPeerIds"/>.</summary>
    public string? SyncPeerId { get; set; }
    /// <summary>Komputery, z którymi synchronizujemy — każdy ma swój folder Ferry Sync\&lt;nazwa&gt; (PROTOCOL 8.3).</summary>
    public List<string> SyncPeerIds { get; set; } = [];
    /// <summary>Nazwa folderu w Ferry Sync dla komputera albo „group:&lt;id&gt;” — ustalona raz (zmiana nazwy nie przenosi plików).</summary>
    public Dictionary<string, string> SyncFolderNames { get; set; } = new();
    /// <summary>Grupy z włączonym wspólnym folderem (PROTOCOL 9.7).</summary>
    public List<string> SyncGroupIds { get; set; } = [];
    /// <summary>Grupy, których członkowie mogą oglądać i sterować tym komputerem (PROTOCOL 9.8).</summary>
    public List<string> GroupControlIds { get; set; } = [];
    /// <summary>„Pytaj przed przyjęciem plików” (PROTOCOL 8.1).</summary>
    public bool ConfirmIncomingFiles { get; set; }
    /// <summary>„Pytaj, zanim drugi komputer zmieni albo usunie moje pliki” w Ferry Sync (PROTOCOL 8.2).</summary>
    public bool ConfirmSyncChanges { get; set; }
    /// <summary>Komputery bez „Łącz automatycznie” — po uruchomieniu Ferry są rozłączone, dopóki nie klikniesz „Połącz”.</summary>
    public List<string> AutoConnectOff { get; set; } = [];
    /// <summary>Główne okno po ręcznym uruchomieniu Ferry (nie przy starcie z Windows).</summary>
    public bool OpenWindowOnLaunch { get; set; } = true;
    /// <summary>Ekran powitalny zamknięty; null = pokaż, jeśli nie ma sparowanych komputerów.</summary>
    public bool? WelcomeDone { get; set; }
    /// <summary>Ostatnio wybrana sekcja głównego okna.</summary>
    public string MainSection { get; set; } = "devices";
    /// <summary>Okno „Sieć”: przełączniki i kolory (id komputera albo „me” → 0xRRGGBB), stałe numery kolorów.</summary>
    public bool GraphShowSync { get; set; } = true;
    public bool GraphShowHistory { get; set; } = true;
    public bool GraphShowGroups { get; set; } = true;
    public bool GraphSpin { get; set; } = true;
    public Dictionary<string, int> GraphDeviceColors { get; set; } = new();
    public Dictionary<string, int> GraphColorSlots { get; set; } = new();
    /// <summary>Pozwól sparowanym komputerom oglądać ten ekran / sterować myszą i klawiaturą.</summary>
    public bool AllowScreenView { get; set; }
    public bool AllowControl { get; set; }
    /// <summary>Do 2.3: jeden komputer wspólnej myszy, jego krawędź i układ — przy starcie przenoszone do list poniżej.</summary>
    public string? KvmPeerId { get; set; }
    public string KvmEdge { get; set; } = "right";
    public KvmLayout? KvmLayout { get; set; }
    /// <summary>Wspólna mysz: komputery (każdy przy swojej krawędzi), krawędź pulpitu (left/right/top/bottom) i układ ekranów
    /// (drugi komputer przyłożony do krawędzi monitora; brak = cała krawędź pulpitu).</summary>
    public List<string> KvmPeerIds { get; set; } = [];
    public Dictionary<string, string> KvmEdges { get; set; } = new();
    public Dictionary<string, KvmLayout> KvmLayouts { get; set; } = new();
    /// <summary>Szybkość kursora na drugim komputerze, docisk do krawędzi (s), martwe rogi, skróty Ctrl+Alt+K / L, pierścień.</summary>
    public double KvmSpeed { get; set; } = 1;
    public double KvmEdgeDelay { get; set; }
    public bool KvmDeadCorners { get; set; }
    public bool KvmHotkeys { get; set; } = true;
    public bool KvmHighlight { get; set; } = true;
    /// <summary>Zamiana Ctrl ↔ ⌘ przy sterowaniu Makiem.</summary>
    public bool SwapCommandControl { get; set; } = true;
    /// <summary>Ostatnio wybrane ustawienia podglądu ekranu.</summary>
    public int ScreenWidth { get; set; } = 1920;
    public int ScreenFps { get; set; } = 30;
    public double ScreenQuality { get; set; } = 0.6;
    public int ScreenDisplay { get; set; }
    /// <summary>Skrót „wyślij zaznaczone pliki” (Ctrl+Alt+F).</summary>
    public bool SendHotkey { get; set; } = true;
    /// <summary>Pozwól sparowanym komputerom widzieć stan tego komputera (bateria, procesor, pamięć, dysk).</summary>
    public bool ShareStatus { get; set; } = true;
    /// <summary>Pozwól sparowanym komputerom pobrać schowek na żądanie (ich skrót Ctrl+Alt+V / ⌃⌥V).</summary>
    public bool AllowClipboardPull { get; set; } = true;
    /// <summary>Skrót Ctrl+Alt+V: wklej schowek drugiego komputera.</summary>
    public bool PasteHotkey { get; set; } = true;

    /// <summary>%APPDATA%\Ferry; zmienna FERRY_DATA = osobny folder (druga kopia do testów na jednym komputerze, zrzuty okien).</summary>
    public static string Folder { get; } = Environment.GetEnvironmentVariable("FERRY_DATA") is { Length: > 0 } custom ? Path.GetFullPath(custom)
        : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Ferry");
    private static string File => Path.Combine(Folder, "settings.json");
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true };

    public static Settings Load()
    {
        try
        {
            if (System.IO.File.Exists(File)) return JsonSerializer.Deserialize<Settings>(System.IO.File.ReadAllText(File)) ?? new Settings();
        }
        catch (Exception)
        {
            try { System.IO.File.Copy(File, File + ".bad", true); } catch { /* trudno */ }
        }
        var fresh = new Settings();
        fresh.Save();
        return fresh;
    }

    public void Save()
    {
        Directory.CreateDirectory(Folder);
        System.IO.File.WriteAllText(File, JsonSerializer.Serialize(this, Json));
    }
}

/// <summary>Uruchamianie z Windows (HKCU\…\Run).</summary>
public static class Autostart
{
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string Name = "Ferry";
    private static string Command => $"\"{Environment.ProcessPath}\" --autostart";

    public static bool IsEnabled
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            return key?.GetValue(Name) is string v && v.Equals(Command, StringComparison.OrdinalIgnoreCase);
        }
    }

    public static void Set(bool enabled)
    {
        using var key = Registry.CurrentUser.CreateSubKey(RunKey);
        if (enabled) key.SetValue(Name, Command);
        else key.DeleteValue(Name, false);
    }
}

/// <summary>Skrót „Ferry” w menu Eksploratora „Wyślij do”.</summary>
public static class SendTo
{
    private static string Shortcut => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.SendTo), "Ferry (Mac i PC).lnk");

    public static bool IsInstalled => File.Exists(Shortcut);

    public static void Set(bool enabled)
    {
        if (!enabled)
        {
            if (File.Exists(Shortcut)) File.Delete(Shortcut);
            return;
        }
        // WScript.Shell tworzy pliki .lnk bez dodatkowych bibliotek.
        var type = Type.GetTypeFromProgID("WScript.Shell") ?? throw new InvalidOperationException("Brak WScript.Shell");
        dynamic shell = Activator.CreateInstance(type)!;
        dynamic link = shell.CreateShortcut(Shortcut);
        link.TargetPath = Environment.ProcessPath;
        link.Arguments = "--send";
        link.IconLocation = Environment.ProcessPath + ",0";
        link.Description = "Wyślij przez Ferry";
        link.Save();
        Marshal.FinalReleaseComObject(link);
        Marshal.FinalReleaseComObject(shell);
    }
}

/// <summary>Folder Pobrane (może być przeniesiony — pytamy system).</summary>
public static class KnownFolders
{
    private static readonly Guid Downloads = new("374DE290-123F-4565-9164-39C4925E467B");

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHGetKnownFolderPath([MarshalAs(UnmanagedType.LPStruct)] Guid id, uint flags, IntPtr token, out string path);

    public static string DownloadsFolder
    {
        get
        {
            try
            {
                if (SHGetKnownFolderPath(Downloads, 0, IntPtr.Zero, out var path) == 0 && !string.IsNullOrEmpty(path)) return path;
            }
            catch (Exception) { /* zapasowo niżej */ }
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
        }
    }

    public static void Open(string path)
    {
        Directory.CreateDirectory(path);
        Process.Start(new ProcessStartInfo("explorer.exe", $"\"{path}\"") { UseShellExecute = true });
    }

    public static void Reveal(string path)
    {
        if (File.Exists(path) || Directory.Exists(path))
            Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
    }
}

/// <summary>Aktualizacje z GitHub Releases (gaddlyfr/Ferry): sprawdzanie, pobranie, podmiana i ponowne uruchomienie.</summary>
public static class Updates
{
    // Lista, nie releases/latest: najnowsze wydanie może mieć tylko paczkę dla Maca (wersje platform mogą się różnić).
    private const string Api = "https://api.github.com/repos/gaddlyfr/Ferry/releases?per_page=20";
    public const string ReleasesPage = "https://github.com/gaddlyfr/Ferry/releases/latest";

    public static Version Current { get; } =
        Assembly.GetExecutingAssembly().GetName().Version is { } v ? new Version(v.Major, v.Minor, Math.Max(v.Build, 0)) : new Version(0, 0, 0);

    public static string CurrentLabel => Current.ToString(3);
    public static WindowsRelease? Latest { get; private set; }
    public static string? Available => Latest is { } r && r.Version > Current ? r.Version.ToString(3) : null;
    public static bool CanInstall => Available != null && Latest?.ExeUrl != null;

    private static HttpClient CreateClient()
    {
        var http = new HttpClient { Timeout = TimeSpan.FromMinutes(5) };
        http.DefaultRequestHeaders.UserAgent.ParseAdd($"Ferry/{CurrentLabel}");
        http.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
        return http;
    }

    public static async Task<bool> CheckAsync()
    {
        try
        {
            using var http = CreateClient();
            Latest = WindowsRelease.ParseList(await http.GetStringAsync(Api));
            return Latest != null;
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// <summary>Pobiera i sprawdza nową wersję, podmienia Ferry.exe. Zwraca ścieżkę do uruchomienia.</summary>
    public static async Task<string> InstallAsync()
    {
        if (Latest is not { } release || !CanInstall) throw new InvalidOperationException("Brak aktualizacji");
        var exe = Environment.ProcessPath ?? throw new InvalidOperationException("Brak ścieżki programu");
        using var http = CreateClient();
        // Do folderu programu (ten sam dysk — podmiana to tylko zmiana nazwy); gdy nie wolno pisać — błąd wyżej.
        var downloaded = await WindowsUpdater.DownloadAsync(release, http, Path.GetDirectoryName(exe)!);
        WindowsUpdater.Replace(exe, downloaded);
        return exe;
    }

    public static void OpenPage() => Process.Start(new ProcessStartInfo(Latest?.PageUrl is { Length: > 0 } url ? url : ReleasesPage) { UseShellExecute = true });
}

/// <summary>Kosz Windows (pliki i foldery można przywrócić).</summary>
public static class RecycleBin
{
    public static void Move(string path)
    {
        if (Directory.Exists(path))
            Microsoft.VisualBasic.FileIO.FileSystem.DeleteDirectory(path, Microsoft.VisualBasic.FileIO.UIOption.OnlyErrorDialogs,
                Microsoft.VisualBasic.FileIO.RecycleOption.SendToRecycleBin);
        else if (File.Exists(path))
            Microsoft.VisualBasic.FileIO.FileSystem.DeleteFile(path, Microsoft.VisualBasic.FileIO.UIOption.OnlyErrorDialogs,
                Microsoft.VisualBasic.FileIO.RecycleOption.SendToRecycleBin);
    }
}

