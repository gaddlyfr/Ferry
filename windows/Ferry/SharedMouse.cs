using System.Runtime.InteropServices;
using System.Threading.Channels;
using Ferry.Core;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;

namespace Ferry;

/// <summary>
/// Wspólna mysz po stronie sterującej (PROTOCOL 6.5): kursor wyjeżdża za krawędź monitora i steruje drugim komputerem
/// (jak SharedMouseController na Macu 2.3). Niskopoziomowe haki myszy i klawiatury działają na osobnym wątku z pętlą
/// komunikatów — muszą odpowiadać szybko, więc czytają tylko kopię układów (<see cref="SetLayouts"/>), a adres drugiego
/// komputera jest ustalany w wątku UI (lista urządzeń należy do niego).
/// </summary>
public sealed class SharedMouseController : IDisposable
{
    /// <summary>Ustawienia z ustawień Ferry: szybkość, docisk do krawędzi, martwe rogi, skróty Ctrl+Alt+K / Ctrl+Alt+L.</summary>
    public sealed record Options(double Speed = 1, double EdgeDelay = 0, bool DeadCorners = false, bool Hotkeys = true)
    {
        public const double MinSpeed = 0.5, MaxSpeed = 3;
    }

    /// <summary>Komputer o danym id, jeśli jest w sieci (wołane w wątku UI).</summary>
    public Func<string, (PairedPeer Peer, string Host, int Port, KvmLayout Layout)?> Target { get; set; } = _ => null;
    public FerryNode? Node { get; set; }
    /// <summary>Nazwa sterowanego komputera albo null (kursor wrócił).</summary>
    public event Action<string?>? Changed;
    public event Action<string>? Failed;
    /// <summary>Kursor zablokowany / odblokowany skrótem Ctrl+Alt+L (z wątku haka).</summary>
    public event Action<bool>? LockChanged;
    /// <summary>Kursor wrócił na ten komputer w punkcie (x, y) — do podświetlenia.</summary>
    public event Action<int, int>? Returned;

    private Thread? _thread;
    private uint _threadId;
    private IntPtr _mouseHook, _keyboardHook;
    private Win32.HookProc? _mouseProc, _keyboardProc; // trzymane, żeby GC ich nie zwolnił
    private volatile bool _active, _connecting, _parked;
    private Win32.POINT _anchor, _edgePoint;
    // Ruch zebrany, gdy kursor już zaparkowany, a sesja jeszcze się łączy — wysyłany na start (szybki ruch nie ginie).
    private readonly object _moveLock = new();
    private double _pendingDx, _pendingDy;
    // Większe skoki to „spóźnione” zdarzenia sprzed przeparkowania kursora (pt liczone od starej pozycji) — pomijane.
    private int _limitX = int.MaxValue, _limitY = int.MaxValue;
    private SharedInput? _session;
    private Channel<InputEvent>? _queue;
    private CancellationTokenSource? _keepAlive;
    private KvmLayout? _layout;
    private DateTime _cooldown = DateTime.MinValue;
    // _altLeft osobno: AltGr = Ctrl + prawy Alt (na polskiej klawiaturze AltGr+L to „ł”) — skróty tylko z lewym Altem.
    private bool _ctrl, _alt, _altLeft;
    private volatile bool _toMac; // drugi komputer to Mac: bez sztucznego Ctrl z AltGr (patrz KeyboardHook)

    // Kopia dla wątku haka (podmieniana w całości z wątku UI).
    private volatile IReadOnlyList<(string Id, KvmLayout Layout)> _layouts = [];
    private volatile Options _options = new();
    // Tylko wątek haka: bramka krawędzi dla bieżących ustawień.
    private EdgeGate _gate = new();
    private Options? _gateFor;

    [DllImport("user32.dll")] private static extern int GetMessage(out MSG msg, IntPtr hwnd, uint min, uint max);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint thread, uint msg, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public Win32.POINT pt; }

    public bool IsRunning => _thread != null;
    public bool IsActive => _active;
    /// <summary>Kursor teraz u drugiego komputera albo w drodze — wtedy nie przyjmujemy jego wspólnej myszy.</summary>
    public bool Busy => _active || _connecting;
    /// <summary>Ten komputer jest teraz sterowany wspólną myszą drugiego — wtedy sam nie przejmuje kursora.</summary>
    public volatile bool Suspended;
    /// <summary>Kursor „przyklejony” do tego komputera (Ctrl+Alt+L albo przełącznik) — nie wyjeżdża przez krawędź.</summary>
    public volatile bool Locked;

    public Options Settings
    {
        get => _options;
        set => _options = value;
    }

    /// <summary>Układy komputerów, na które może wyjechać kursor (kolejność = pierwszeństwo przy wspólnej krawędzi).</summary>
    public void SetLayouts(IReadOnlyList<(string Id, KvmLayout Layout)> layouts) => _layouts = layouts;

    public void Start()
    {
        if (_thread != null) return;
        _thread = new Thread(() =>
        {
            _threadId = GetCurrentThreadId();
            _mouseProc = MouseHook;
            _keyboardProc = KeyboardHook;
            var module = Win32.GetModuleHandle(null);
            _mouseHook = Win32.SetWindowsHookEx(Win32.WH_MOUSE_LL, _mouseProc, module, 0);
            _keyboardHook = Win32.SetWindowsHookEx(Win32.WH_KEYBOARD_LL, _keyboardProc, module, 0);
            while (GetMessage(out _, IntPtr.Zero, 0, 0) > 0) { }
            Win32.UnhookWindowsHookEx(_mouseHook);
            Win32.UnhookWindowsHookEx(_keyboardHook);
        }) { IsBackground = true, Name = "Ferry.SharedMouse" };
        _thread.Start();
    }

    public void Stop()
    {
        Release(null);
        if (_thread == null) return;
        PostThreadMessage(_threadId, 0x0012 /* WM_QUIT */, IntPtr.Zero, IntPtr.Zero);
        _thread = null;
    }

    /// <summary>Blokada ekranu albo uśpienie: kursor wraca do tego komputera, łączenie w toku nie przejmie myszy.</summary>
    public void ReleaseForLock()
    {
        _cooldown = DateTime.UtcNow.AddSeconds(2);
        Release(null);
    }

    // ------------------------------------------------------------------ haki (wątek „Ferry.SharedMouse”)

    private IntPtr MouseHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0) return Win32.CallNextHookEx(_mouseHook, code, wParam, lParam);
        try
        {
            if (HandleMouse((int)wParam, Marshal.PtrToStructure<Win32.MSLLHOOKSTRUCT>(lParam))) return 1;
        }
        catch (Exception e)
        {
            // Wyjątek w haku nie może zatrzymać myszy w całym systemie — zdarzenie idzie dalej, błąd do dziennika.
            WindowsH264.Log($"Wspólna mysz (hak myszy): {e}");
        }
        return Win32.CallNextHookEx(_mouseHook, code, wParam, lParam);
    }

    /// <summary>true = zdarzenie przechwycone (ten komputer go nie dostaje).</summary>
    private bool HandleMouse(int message, Win32.MSLLHOOKSTRUCT info)
    {
        if ((info.flags & Win32.LLMHF_INJECTED) != 0) return false;
        var speed = _options.Speed;
        if (!_active)
        {
            if (_parked)
            {
                // Łączenie w toku: kursor już schowany na środku — ruch zbieramy, kliknięcia i kółko pomijamy.
                if (message == Win32.WM_MOUSEMOVE)
                {
                    int px = info.pt.X - _anchor.X, py = info.pt.Y - _anchor.Y;
                    if (Math.Abs(px) <= _limitX && Math.Abs(py) <= _limitY)
                        lock (_moveLock) { _pendingDx += px * speed; _pendingDy += py * speed; }
                }
                return true;
            }
            // Ruch, który dotknął krawędzi, nie może dojść do systemu po zaparkowaniu kursora (cofnąłby go na krawędź).
            return message == Win32.WM_MOUSEMOVE && CheckEdge(info.pt);
        }
        switch (message)
        {
            case Win32.WM_MOUSEMOVE:
                int dx = info.pt.X - _anchor.X, dy = info.pt.Y - _anchor.Y;
                if (Math.Abs(dx) > _limitX || Math.Abs(dy) > _limitY) break;
                if (dx != 0 || dy != 0) Enqueue(InputEvent.Rel(dx * speed, dy * speed));
                break;
            case Win32.WM_LBUTTONDOWN: Enqueue(InputEvent.Press(0, true)); break;
            case Win32.WM_LBUTTONUP:
                Enqueue(InputEvent.Press(0, false));
                EndLocalPress();
                break;
            case Win32.WM_RBUTTONDOWN: Enqueue(InputEvent.Press(1, true)); break;
            case Win32.WM_RBUTTONUP: Enqueue(InputEvent.Press(1, false)); break;
            case Win32.WM_MBUTTONDOWN: Enqueue(InputEvent.Press(2, true)); break;
            case Win32.WM_MBUTTONUP: Enqueue(InputEvent.Press(2, false)); break;
            case Win32.WM_XBUTTONDOWN or Win32.WM_XBUTTONUP:
                // Boczne „wstecz” (XBUTTON1) i „dalej” (XBUTTON2) = 3 i 4 w protokole (od Mac 2.3).
                int button = (int)((info.mouseData >> 16) & 0xFFFF) switch { Win32.XBUTTON1 => 3, Win32.XBUTTON2 => 4, _ => -1 };
                if (button > 0) Enqueue(InputEvent.Press(button, message == Win32.WM_XBUTTONDOWN));
                break;
            case Win32.WM_MOUSEWHEEL: Enqueue(InputEvent.Scroll(0, -(short)(info.mouseData >> 16) / 120.0)); break;
            case Win32.WM_MOUSEHWHEEL: Enqueue(InputEvent.Scroll((short)(info.mouseData >> 16) / 120.0, 0)); break;
        }
        return true; // przechwycone — kursor tego komputera stoi w miejscu
    }

    private IntPtr KeyboardHook(int code, IntPtr wParam, IntPtr lParam)
    {
        if (code < 0) return Win32.CallNextHookEx(_keyboardHook, code, wParam, lParam);
        try
        {
            if (HandleKey((int)wParam, Marshal.PtrToStructure<Win32.KBDLLHOOKSTRUCT>(lParam))) return 1;
        }
        catch (Exception e)
        {
            WindowsH264.Log($"Wspólna mysz (hak klawiatury): {e}");
        }
        return Win32.CallNextHookEx(_keyboardHook, code, wParam, lParam);
    }

    private bool HandleKey(int message, Win32.KBDLLHOOKSTRUCT info)
    {
        if ((info.flags & Win32.LLKHF_INJECTED) != 0) return false;
        bool down = message is Win32.WM_KEYDOWN or Win32.WM_SYSKEYDOWN;
        var keyCode = KeyMap.CodeForWindows((ushort)info.vkCode, (info.flags & Win32.LLKHF_EXTENDED) != 0);
        if (keyCode is "ControlLeft" or "ControlRight") _ctrl = down;
        if (keyCode is "AltLeft" or "AltRight") _alt = down;
        if (keyCode is "AltLeft") _altLeft = down;
        bool hotkeys = _options.Hotkeys && _ctrl && _altLeft;
        if (!_active) return hotkeys && HandleHotkey(keyCode, down);
        // AltGr (ą, ę, ś…) = sztuczny lewy Ctrl (scanCode 0x21D) + prawy Alt. Na Macu (Polski Pro) te znaki to sam ⌥,
        // a Ctrl (po zamianie ⌘) robił z nich skrót — sztucznego Ctrl do Maca nie wysyłamy.
        if (_toMac && info.vkCode == 0xA2 && (info.scanCode & 0x200) != 0) return true;
        // Awaryjny powrót: Ctrl+Alt+Esc; ze skrótami także Ctrl+Alt+K (przełącz z powrotem).
        if (_ctrl && _alt && keyCode == "Escape" || hotkeys && keyCode == "KeyK")
        {
            if (down) Release(null);
            return true;
        }
        if (keyCode != null) Enqueue(InputEvent.Key(keyCode, down));
        return true;
    }

    /// <summary>Ctrl+Alt+K — kursor na drugi komputer (środek wspólnej krawędzi) bez ruszania myszą; Ctrl+Alt+L — blokada
    /// kursora na tym komputerze. true = skrót obsłużony (zdarzenie nie trafia do programów).</summary>
    private bool HandleHotkey(string? keyCode, bool down)
    {
        switch (keyCode)
        {
            case "KeyL":
                if (down)
                {
                    Locked = !Locked;
                    LockChanged?.Invoke(Locked);
                }
                return true;
            case "KeyK":
                if (!down || Suspended || _connecting || _parked || Node == null || _layouts is not [var (id, layout), ..]) return true;
                var (start, end) = layout.Segment;
                int middle = (start + end) / 2;
                var point = layout.Edge switch
                {
                    ScreenEdge.Right => new Win32.POINT { X = layout.Monitor.Right - 1, Y = middle },
                    ScreenEdge.Left => new Win32.POINT { X = layout.Monitor.X, Y = middle },
                    ScreenEdge.Top => new Win32.POINT { X = middle, Y = layout.Monitor.Y },
                    _ => new Win32.POINT { X = middle, Y = layout.Monitor.Bottom - 1 },
                };
                if (layout.Exit(point.X, point.Y) is not { } position) return true;
                if (Locked)
                {
                    Locked = false;
                    LockChanged?.Invoke(false);
                }
                BeginCrossing(id, layout, position, point, held: false);
                return true;
            default:
                return false;
        }
    }

    /// <summary>Najpierw tania geometria (wołane przy każdym ruchu myszy). true = kursor zaparkowany (zdarzenie trzeba połknąć).</summary>
    private bool CheckEdge(Win32.POINT point)
    {
        if (Suspended || Locked || _connecting || DateTime.UtcNow < _cooldown || Node == null) return false;
        var layouts = _layouts;
        if (layouts.Count == 0) return false;
        // Pierwszy komputer, przez którego krawędź właśnie wyjeżdża kursor (kilka komputerów = kilka krawędzi).
        foreach (var (id, layout) in layouts)
        {
            if (layout.Exit(point.X, point.Y) is not { } position) continue;
            var options = _options;
            if (!ReferenceEquals(options, _gateFor))
            {
                _gate = new EdgeGate(options.EdgeDelay, options.DeadCorners ? EdgeGate.Corner : 0);
                _gateFor = options;
            }
            if (!_gate.Allows(layout, point.X, point.Y)) return false;
            // Lewy przycisk wciśnięty przy krawędzi = coś jest przeciągane (może pliki — PROTOCOL 7.5).
            return BeginCrossing(id, layout, position, point, held: (GetAsyncKeyState(0x01) & 0x8000) != 0);
        }
        _gate.Reset();
        return false;
    }

    /// <summary>Start przejścia: kursor znika (bez przeciągania), a w tle łączymy się z drugim komputerem.</summary>
    private bool BeginCrossing(string peerId, KvmLayout layout, double position, Win32.POINT point, bool held)
    {
        var node = Node!;
        _connecting = true;
        _layout = layout;
        _anchor = point;
        _edgePoint = point;
        var bounds = Forms.Screen.FromPoint(new Drawing.Point(point.X, point.Y)).Bounds;
        _limitX = Math.Max(bounds.Width / 3, 50);
        _limitY = Math.Max(bounds.Height / 3, 50);
        // Kursor od razu parkujemy na środku monitora (i ukrywamy): przy krawędzi Windows przycina ruch w stronę drugiego
        // komputera (pt w haku stoi na krawędzi), a ruch w trakcie łączenia zbieramy i wysyłamy na start.
        // Przy przeciąganiu zostaje przy krawędzi — tam jest „łapacz”, a przesunięcie kursora przesunęłoby przeciągane okno.
        if (!held)
        {
            lock (_moveLock) { _pendingDx = 0; _pendingDy = 0; }
            _anchor = new Win32.POINT { X = bounds.X + bounds.Width / 2, Y = bounds.Y + bounds.Height / 2 };
            ShowHider(_anchor);
            Win32.SetCursorPos(_anchor.X, _anchor.Y);
            _parked = true;
            // Wolne łączenie (słabe Wi-Fi, kilka adresów do sprawdzenia): mysz nie może być „zamrożona” — po chwili kursor
            // wraca na krawędź, a przejście i tak nastąpi po połączeniu.
            _ = Task.Delay(1500).ContinueWith(_ =>
            {
                lock (_moveLock)
                {
                    if (!_parked || _active) return;
                    _parked = false;
                    _pendingDx = 0;
                    _pendingDy = 0;
                }
                HideHider();
                Win32.SetCursorPos(_edgePoint.X, _edgePoint.Y);
            });
        }
        _ = Task.Run(async () =>
        {
            try
            {
                // Adres drugiego komputera z listy urządzeń — w wątku UI (lista należy do niego).
                var target = await System.Windows.Application.Current.Dispatcher.InvokeAsync(() => Target(peerId));
                if (target is not { } t) throw new OperationCanceledException();
                _toMac = t.Peer.Platform == "mac";
                var files = held ? await CatchDraggedAsync(point, layout.Edge) : null;
                var session = await node.OpenSharedAsync(t.Peer, t.Host, t.Port, layout.Edge.Opposite(), Math.Clamp(position, 0, 1), layout.Display);
                if (files != null)
                {
                    // Pliki: zapowiedź w sesji myszy + wysyłka osobno (bez kvm-drag po drugiej stronie — zwyczajnie do Pobranych).
                    var batch = Guid.NewGuid().ToString("N");
                    if (session.CanDrag) await session.SendDragAsync(batch, files.Select(f => System.IO.Path.GetFileName(f.TrimEnd('\\'))));
                    _ = Task.Run(() => node.SendFilesAsync(files, t.Peer, t.Host, t.Port, dragBatch: session.CanDrag ? batch : null)
                        .ContinueWith(task => { if (task.Exception?.InnerException is { } ex) Failed?.Invoke(ex.Message); }));
                }
                _localHeld = held;
                Capture(session, t.Peer.Name);
            }
            catch (Exception e)
            {
                // Bez celu (poza siecią) — krótka przerwa i bez komunikatu; błąd łączenia — dłuższa i komunikat.
                bool noTarget = e is OperationCanceledException;
                _cooldown = DateTime.UtcNow.AddSeconds(noTarget ? 1 : 3);
                if (_parked)
                {
                    _parked = false;
                    HideHider();
                    Win32.SetCursorPos(_edgePoint.X, _edgePoint.Y);
                }
                CloseCatcher();
                if (!noTarget) Failed?.Invoke(e.Message);
            }
            finally
            {
                _connecting = false;
            }
        });
        return _parked;
    }

    // ------------------------------------------------------------------ przeciąganie plików przez krawędź (nadawca)

    private DropCatcher? _catcher;
    private volatile bool _localHeld;

    /// <summary>Pokazuje „łapacz” pod kursorem i czeka chwilę, czy przeciąganie niesie pliki. null = nie pliki (np. okno, zaznaczenie).</summary>
    private async Task<List<string>?> CatchDraggedAsync(Win32.POINT point, ScreenEdge edge)
    {
        var ui = System.Windows.Application.Current.Dispatcher;
        var catcher = await ui.InvokeAsync(() =>
        {
            var c = new DropCatcher();
            c.PlaceAt(point.X, point.Y);
            return c;
        });
        _catcher = catcher;
        // Ruch o piksel w głąb ekranu i z powrotem — przeciąganie zauważa nowe okno pod kursorem.
        var (dx, dy) = edge switch { ScreenEdge.Right => (-1, 0), ScreenEdge.Left => (1, 0), ScreenEdge.Top => (0, 1), _ => (0, -1) };
        Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_MOVE, dx, dy));
        await Task.Delay(40);
        Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_MOVE, -dx, -dy));
        var winner = await Task.WhenAny(catcher.Files.Task, Task.Delay(400));
        if (winner == catcher.Files.Task) return catcher.Files.Task.Result;
        // Bez plików (np. przeciągane okno) łapacz zostaje — puszczenie u nas trafi w niego, a nie w przypadkowe okno przy krawędzi.
        return null;
    }

    private void CloseCatcher()
    {
        if (_catcher is not { } catcher) return;
        _catcher = null;
        catcher.Dispatcher.BeginInvoke(catcher.Close);
    }

    /// <summary>Przycisk był wciśnięty u nas przed przejęciem myszy, a jego puszczenie poszło do drugiego komputera —
    /// puszczamy go też tutaj (wstrzyknięte), żeby przeciąganie / zaznaczenie u nas się skończyło (upuszczenie na „łapacz” jest odrzucane).</summary>
    private void EndLocalPress()
    {
        if (!_localHeld) return;
        _localHeld = false;
        _ = Task.Run(async () =>
        {
            await Task.Delay(30);
            Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_LEFTUP));
            await Task.Delay(300);
            CloseCatcher();
        });
    }

    // ------------------------------------------------------------------ sesja

    private void Capture(SharedInput session, string peerName)
    {
        _session = session;
        _queue = Channel.CreateUnbounded<InputEvent>(new UnboundedChannelOptions { SingleReader = true });
        var queue = _queue;
        if (!_parked)
        {
            // Bez wcześniejszego parkowania (przeciąganie albo wolne łączenie): ukrycie teraz, przy przejęciu.
            if (!_localHeld) ShowHider(_anchor);
            Win32.SetCursorPos(_anchor.X, _anchor.Y);
        }
        lock (_moveLock)
        {
            // Ruch z czasu łączenia idzie pierwszy, potem już na bieżąco.
            if (_pendingDx != 0 || _pendingDy != 0) queue.Writer.TryWrite(InputEvent.Rel(_pendingDx, _pendingDy));
            _pendingDx = 0;
            _pendingDy = 0;
            _active = true;
            _parked = false;
        }
        HandOverModifiers(queue);
        _ = Task.Run(async () =>
        {
            await foreach (var e in queue.Reader.ReadAllAsync())
            {
                try { await session.SendAsync(e); } catch (Exception) { break; }
            }
        });
        // Mysz stojąca na drugim komputerze dłużej niż 2 min nie może zakończyć sesji (kursor wracał sam).
        var keepAlive = new CancellationTokenSource();
        _keepAlive = keepAlive;
        _ = Task.Run(async () =>
        {
            try
            {
                while (true)
                {
                    await Task.Delay(SharedInput.KeepAliveInterval, keepAlive.Token);
                    await session.KeepAliveAsync();
                }
            }
            catch (Exception) { } // koniec sesji
        });
        _ = Task.Run(async () => Release(await session.WaitForLeaveAsync()));
        Changed?.Invoke(peerName);
    }

    /// <summary>Modyfikatory przytrzymane w chwili przejścia (np. Shift przy zaznaczaniu): ich puszczenie pójdzie już do drugiego
    /// komputera, więc tam je wciskamy, a tutaj puszczamy — inaczej ten komputer myślał, że Shift/Ctrl są wciąż wciśnięte.</summary>
    private void HandOverModifiers(Channel<InputEvent> queue)
    {
        foreach (var (code, vk) in new (string, ushort)[]
                 {
                     ("ShiftLeft", 0xA0), ("ShiftRight", 0xA1), ("ControlLeft", 0xA2), ("ControlRight", 0xA3),
                     ("AltLeft", 0xA4), ("AltRight", 0xA5), ("MetaLeft", 0x5B), ("MetaRight", 0x5C),
                 })
        {
            if ((GetAsyncKeyState(vk) & 0x8000) == 0) continue;
            queue.Writer.TryWrite(InputEvent.Key(code, true));
            Win32.Send(Win32.Key(vk, false, KeyMap.IsExtended(code)));
        }
    }

    private void Enqueue(InputEvent e) => _queue?.Writer.TryWrite(e);

    private CursorHider? _hider;

    private void ShowHider(Win32.POINT point)
    {
        try
        {
            // Asynchronicznie: wołane z wątku haka myszy, który nie może czekać na okno (Windows wyłącza zbyt wolne haki).
            System.Windows.Application.Current.Dispatcher.InvokeAsync(() =>
            {
                _hider ??= new CursorHider();
                _hider.PlaceAt(point.X, point.Y);
            });
        }
        catch (Exception) { } // bez ukrycia kursor jest po prostu widoczny na środku ekranu
    }

    private void HideHider()
    {
        // Przez tę samą kolejkę co pokazanie — nawet gdy okienko jeszcze się nie pojawiło, zniknie zaraz po nim.
        try { System.Windows.Application.Current.Dispatcher.InvokeAsync(() => _hider?.Hide()); }
        catch (Exception) { }
    }

    /// <summary>Oddaje kursor temu komputerowi (przy krawędzi, w miejscu position).</summary>
    private void Release(double? position)
    {
        if (!_active) return;
        _parked = false;
        _active = false;
        _keepAlive?.Cancel();
        _keepAlive = null;
        _queue?.Writer.TryComplete();
        _queue = null;
        _session?.Dispose();
        _session = null;
        var p = Math.Clamp(position ?? 0.5, 0, 1);
        var layout = _layout;
        _cooldown = DateTime.UtcNow.AddMilliseconds(600);
        HideHider();
        Changed?.Invoke(null);
        if (_localHeld)
        {
            // Najpierw puszczenie u nas — jeszcze nad „łapaczem” (odrzuca upuszczenie), dopiero potem kursor wraca na ekran.
            _localHeld = false;
            Win32.Send(Win32.Mouse(Win32.MOUSEEVENTF_LEFTUP));
            _ = Task.Run(async () =>
            {
                await Task.Delay(200);
                MoveBack(layout, p);
                CloseCatcher();
            });
            return;
        }
        CloseCatcher();
        MoveBack(layout, p);
    }

    private void MoveBack(KvmLayout? layout, double position)
    {
        if (layout == null) return;
        var (x, y) = layout.Entry(position, inset: 40);
        Win32.SetCursorPos(x, y);
        Returned?.Invoke(x, y);
    }

    public void Dispose() => Stop();
}
