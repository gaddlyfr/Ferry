using System.Diagnostics;
using System.IO;
using Ferry.Core;
using System.IO.Pipes;
using System.Windows;
using System.Windows.Threading;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;

namespace Ferry;

public partial class App : Application
{
    // Osobny folder danych (FERRY_DATA) = osobna kopia programu.
    private static readonly string InstanceSuffix = Environment.GetEnvironmentVariable("FERRY_DATA") is { Length: > 0 } d
        ? "." + Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(Path.GetFullPath(d).ToLowerInvariant())))[..12] : "";
    private static readonly string MutexName = "Ferry.SingleInstance.v1" + InstanceSuffix;
    private static readonly string PipeName = "Ferry.Pipe.v1" + InstanceSuffix;

    private Mutex? _mutex;
    private AppModel? _model;
    private MainWindow? _window;
    private AppWindow? _appWindow;
    private Forms.NotifyIcon? _tray;
    private readonly Dictionary<string, PairingWindow> _pairing = new();
    private string? _balloonPath;
    private SendHotkey? _hotkey;
    private bool _updateAnnounced;

    /// <summary>Pobiera, podmienia i uruchamia nową wersję (stara zamyka się po zwolnieniu blokady jednej kopii).</summary>
    public async Task InstallUpdateAsync()
    {
        try
        {
            var exe = await Updates.InstallAsync();
            _mutex?.ReleaseMutex();
            _mutex?.Dispose();
            _mutex = null;
            Process.Start(new ProcessStartInfo(exe, "--updated") { UseShellExecute = false });
            Quit();
        }
        catch (Exception e)
        {
            Balloon("Aktualizacja nie powiodła się", e.Message + " Kliknij, żeby pobrać ręcznie.", null, Updates.ReleasesPage);
        }
    }

    protected override void OnStartup(StartupEventArgs e)
    {
        WindowsH264.LogFolder = Settings.Folder;
        var sendPaths = SendArgs(e.Args);
        var updated = e.Args.Contains("--updated");
        _mutex = new Mutex(true, MutexName, out bool isFirst);
        // Po aktualizacji stara wersja jeszcze chwilę się zamyka — czekamy na nią.
        for (int i = 0; updated && !isFirst && i < 40; i++)
        {
            Thread.Sleep(250);
            try { isFirst = _mutex.WaitOne(0); } catch (AbandonedMutexException) { isFirst = true; }
        }
        if (!isFirst)
        {
            // Już działa — przekazujemy pliki („Wyślij do”) albo prośbę o pokazanie okna.
            ForwardToRunningInstance(sendPaths);
            Shutdown();
            return;
        }

        base.OnStartup(e);
        // Błędy, które inaczej by zniknęły bez śladu (wątek UI, wątki w tle, zadania) — do ferry.log, do diagnozy na PC.
        DispatcherUnhandledException += (_, args) =>
        {
            WindowsH264.Log($"Błąd w wątku UI: {args.Exception}");
            args.Handled = true;
        };
        AppDomain.CurrentDomain.UnhandledException += (_, args) => WindowsH264.Log($"Błąd w wątku w tle: {args.ExceptionObject}");
        TaskScheduler.UnobservedTaskException += (_, args) =>
        {
            WindowsH264.Log($"Nieobsłużony błąd zadania: {args.Exception.InnerException ?? args.Exception}");
            args.SetObserved();
        };

        _model = new AppModel();
        _model.PairingRequested += ShowPairing;
        _model.PairingFinished += id => { if (_pairing.Remove(id, out var w)) w.Close(); };
        _model.Notify += (title, body, path) => Balloon(title, body, path);
        _window = new MainWindow(_model);
        _window.WindowRequested += ShowAppWindow;
        _model.ApprovalRequested += _ => OnApproval();
        _window.QuitRequested += Quit;
        CreateTray();
        _model.Start();
        _model.RemoteNotice += text => Balloon(text, "Możesz to wyłączyć w ustawieniach Ferry.", null);
        _hotkey = new SendHotkey();
        _hotkey.Pressed += paths =>
        {
            if (paths.Count == 0) System.Media.SystemSounds.Beep.Play();
            else HandleSend(paths);
        };
        _hotkey.Enabled = _model.Settings.SendHotkey;
        _model.HotkeyChanged += enabled => _hotkey.Enabled = enabled;
        _hotkey.PasteEnabled = _model.Settings.PasteHotkey;
        _model.PasteHotkeyChanged += enabled => _hotkey.PasteEnabled = enabled;
        _hotkey.PastePressed += async () =>
        {
            if (_model.PasteSource() is not { } source)
            {
                Balloon("Wklej z drugiego komputera", "Żaden sparowany komputer nie jest w sieci (albo jest ich kilka — wybierz w menu Więcej → Pobierz schowek).", null);
                return;
            }
            if (await _model.PullClipboardAsync(source, paste: true) is { } error) Balloon($"Schowek z: {source.Name}", error, null);
        };
        ListenForOtherInstances();

        // Aktualizacje: chwilę po starcie, potem co 6 godzin; instalacja sama, gdy nic się nie dzieje (co 30 min ponowna próba).
        var updates = new DispatcherTimer { Interval = TimeSpan.FromSeconds(30) };
        var lastCheck = DateTime.MinValue;
        updates.Tick += async (_, _) =>
        {
            updates.Interval = TimeSpan.FromMinutes(30);
            if (!_model.Settings.CheckUpdates) return;
            if (DateTime.UtcNow - lastCheck > TimeSpan.FromHours(6))
            {
                lastCheck = DateTime.UtcNow;
                await Updates.CheckAsync();
            }
            if (Updates.Available is not { } version) return;
            if (_model.Settings.AutoInstallUpdates && Updates.CanInstall && _model.CanRestartNow) await InstallUpdateAsync();
            else if (!_updateAnnounced)
            {
                _updateAnnounced = true;
                Balloon("Ferry — nowa wersja", $"Dostępna wersja {version}. Kliknij, żeby pobrać.", null, Updates.ReleasesPage);
            }
        };
        updates.Start();
        if (updated)
        {
            _ = WindowsUpdater.CleanupAsync(Environment.ProcessPath!);
            Balloon("Ferry zaktualizowany", $"Wersja {Updates.CurrentLabel}.", null);
        }

        if (sendPaths.Count > 0) HandleSend(sendPaths);
        else if (!e.Args.Contains("--autostart") && !updated)
        {
            // Ręczne uruchomienie: główne okno (ustawienie, domyślnie wł.); start z Windows — tylko zasobnik.
            if (_model.OpenWindowOnLaunch || _model.ShowsWelcome) ShowAppWindow(null);
            else
            {
                Balloon("Ferry działa w tle", "Kliknij ikonę w zasobniku, żeby wysłać pliki albo sparować komputer.", null);
                _window.ShowNearTray();
            }
        }
    }

    // ------------------------------------------------------------------ główne okno

    /// <summary>Główne okno na wybranej sekcji (null = ostatnio wybrana). Jedno naraz; po zamknięciu strona jest usuwana.</summary>
    private void ShowAppWindow(string? section)
    {
        if (_model == null) return;
        _window?.Hide();
        if (_appWindow is not { IsLoaded: true })
        {
            _appWindow = new AppWindow(_model);
            _appWindow.Closed += (_, _) => _appWindow = null;
            _appWindow.Show();
        }
        if (section != null) _appWindow.Select(section);
        _appWindow.Bring();
    }

    /// <summary>Prośba „Akceptuj / Odrzuć”: dymek bywa niewidoczny (Skupienie), więc pokazujemy też pasek — w oknie, jeśli jest otwarte,
    /// inaczej nad zasobnikiem.</summary>
    private void OnApproval()
    {
        if (_appWindow is { IsLoaded: true }) _appWindow.Bring();
        else _window?.ShowNearTray();
    }

    private static List<string> SendArgs(string[] args)
    {
        int i = Array.IndexOf(args, "--send");
        return i < 0 ? [] : args.Skip(i + 1).Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
    }

    // ------------------------------------------------------------------ jedna kopia programu

    private static void ForwardToRunningInstance(List<string> paths)
    {
        try
        {
            using var pipe = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
            pipe.Connect(2000);
            using var writer = new StreamWriter(pipe);
            writer.WriteLine(paths.Count > 0 ? "send" : "show");
            foreach (var path in paths) writer.WriteLine(path);
        }
        catch (Exception) { /* pierwsza kopia nie odpowiada — trudno */ }
    }

    private void ListenForOtherInstances()
    {
        var thread = new Thread(() =>
        {
            while (true)
            {
                try
                {
                    using var pipe = new NamedPipeServerStream(PipeName, PipeDirection.In, 1);
                    pipe.WaitForConnection();
                    using var reader = new StreamReader(pipe);
                    var command = reader.ReadLine();
                    var paths = new List<string>();
                    while (reader.ReadLine() is { } line) if (line.Length > 0) paths.Add(line);
                    Dispatcher.BeginInvoke(() =>
                    {
                        if (command == "send" && paths.Count > 0) HandleSend(paths);
                        else ShowAppWindow(null);
                    });
                }
                catch (Exception)
                {
                    Thread.Sleep(500);
                }
            }
        }) { IsBackground = true, Name = "Ferry.Pipe" };
        thread.Start();
    }

    private void HandleSend(List<string> paths)
    {
        if (_model == null || _window == null) return;
        var targets = _model.OnlinePaired;
        if (targets.Count == 0)
        {
            // Jeden sparowany komputer poza siecią → do kolejki (pójdzie sam, gdy się pojawi).
            var paired = _model.Devices.Where(d => d.Paired).ToList();
            if (paired.Count == 1)
            {
                _model.SendFiles(paths, paired[0]);
                return;
            }
            _model.PendingFiles = paths;
            _window.ShowNearTray();
            Balloon("Brak komputerów w sieci", "Wybierz komputer — pliki poczekają w kolejce, aż pojawi się w sieci.", null);
            return;
        }
        if (_model.SendFromExplorer(paths)) _window.ShowNearTray();
        else Balloon($"Wysyłam do: {targets[0].Name}", string.Join(", ", paths.Select(Path.GetFileName)), null);
    }

    // ------------------------------------------------------------------ parowanie

    private Task<bool> ShowPairing(PairingRequest request)
    {
        if (_pairing.Remove(request.PeerId, out var old)) old.Close();
        var window = new PairingWindow(request);
        _pairing[request.PeerId] = window;
        window.Closed += (_, _) => { if (_pairing.TryGetValue(request.PeerId, out var w) && w == window) _pairing.Remove(request.PeerId); };
        window.Show();
        window.Activate();
        if (request.Incoming) Balloon($"Parowanie: {request.Name}", $"Kod: {Core.FerryCrypto.FormatCode(request.Code)}", null);
        return window.Decision;
    }

    // ------------------------------------------------------------------ zasobnik

    private void CreateTray()
    {
        _tray = new Forms.NotifyIcon
        {
            Icon = Drawing.Icon.ExtractAssociatedIcon(Environment.ProcessPath!) ?? Drawing.SystemIcons.Application,
            Text = "Ferry",
            Visible = true,
        };
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("Otwórz okno Ferry", null, (_, _) => ShowAppWindow(null));
        menu.Items.Add("Folder Ferry", null, (_, _) => _model?.OpenDownloads());
        menu.Items.Add("Telefon (kod QR)…", null, (_, _) => ShowAppWindow("phone"));
        menu.Items.Add("Ustawienia…", null, (_, _) => ShowAppWindow("settings"));
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Zakończ", null, (_, _) => Quit());
        WindowTheme.Apply(menu);
        _tray.ContextMenuStrip = menu;
        _tray.MouseClick += (_, args) => { if (args.Button == Forms.MouseButtons.Left) _window?.Toggle(); };
        _tray.BalloonTipClicked += (_, _) =>
        {
            if (_balloonPath == null) return;
            if (_balloonPath.StartsWith("https://")) Updates.OpenPage();
            else KnownFolders.Reveal(_balloonPath);
        };
    }

    private void Balloon(string title, string body, string? path, string? url = null)
    {
        if (_tray == null) return;
        _balloonPath = url ?? path;
        _tray.ShowBalloonTip(4000, title, body.Length > 0 ? body : " ", Forms.ToolTipIcon.None);
    }

    private bool _quitting;

    /// <summary>Zamykanie: połączone komputery dostają „pause / quit” (najwyżej 1,5 s) i od razu pokazują „Ferry wyłączony
    /// na drugim komputerze”; po ponownym uruchomieniu wracamy przez „resume / auto”. Dotyczy też restartu po aktualizacji.</summary>
    private async void Quit()
    {
        if (_quitting) return;
        _quitting = true;
        _hotkey?.Dispose();
        if (_tray != null) _tray.Visible = false;
        _tray?.Dispose();
        _appWindow?.Close();
        _window?.Hide();
        if (_model != null)
        {
            try { await _model.AnnounceQuitAsync(); } catch (Exception) { }
            _model.Dispose();
        }
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        if (_tray != null) _tray.Visible = false;
        _mutex?.Dispose();
        base.OnExit(e);
    }
}
