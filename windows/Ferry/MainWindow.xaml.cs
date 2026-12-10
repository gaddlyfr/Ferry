using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using Microsoft.Win32;

namespace Ferry;

/// <summary>Okienko nad zasobnikiem: urządzenia, upuszczanie plików, przesyłanie.</summary>
public partial class MainWindow : Window
{
    private readonly AppModel _model;

    public event Action? SettingsRequested;
    public event Action? QuitRequested;

    public MainWindow(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        Deactivated += (_, _) => { if (!_keepOpen) Hide(); };
    }

    private bool _keepOpen;

    /// <summary>Pokazuje okno w prawym dolnym rogu, nad paskiem zadań.</summary>
    public void ShowNearTray()
    {
        _model.AnnounceNow();
        _model.Refresh();
        Show();
        UpdateLayout();
        // Okno ma 14 px marginesu na cień — sam margines daje odstęp od krawędzi.
        var area = SystemParameters.WorkArea;
        Left = area.Right - ActualWidth;
        Top = area.Bottom - ActualHeight;
        Activate();
        AnimateIn();
    }

    /// <summary>Krótkie wsunięcie od dołu z pojawieniem (jak wysuwane okna Windows 11).</summary>
    private void AnimateIn()
    {
        var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
        var time = TimeSpan.FromMilliseconds(180);
        Root.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, time) { EasingFunction = ease });
        Slide.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(16, 0, time) { EasingFunction = ease });
    }

    public void Toggle()
    {
        if (IsVisible) Hide(); else ShowNearTray();
    }

    private static DeviceVM? DeviceOf(object sender) => (sender as FrameworkElement)?.DataContext as DeviceVM;

    private void OnSettings(object sender, RoutedEventArgs e) => SettingsRequested?.Invoke();
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();

    private HistoryWindow? _history;
    private PhoneWindow? _phone;

    private void OnPhone(object sender, RoutedEventArgs e) => OpenPhone();

    /// <summary>Okno „Telefon” (jedno naraz — serwer dla telefonu działa, dopóki jest otwarte).</summary>
    public void OpenPhone()
    {
        Hide();
        if (_phone is { IsLoaded: true })
        {
            _phone.Activate();
            return;
        }
        try
        {
            _phone = new PhoneWindow(_model);
            _phone.Show();
            _phone.Activate();
        }
        catch (Exception ex)
        {
            MessageBox.Show(ex.Message, "Ferry");
        }
    }

    private void OnHistory(object sender, RoutedEventArgs e)
    {
        Hide();
        if (_history is { IsLoaded: true })
        {
            _history.Activate();
            return;
        }
        _history = new HistoryWindow(_model);
        _history.Show();
        _history.Activate();
    }
    private void OnCancelPending(object sender, RoutedEventArgs e) => _model.PendingFiles = [];
    private void OnClearTransfers(object sender, RoutedEventArgs e) => _model.ClearFinished();
    private void OnPair(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.Pair(d); }
    private void OnSendClipboard(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.SendClipboard(d); }
    private void OnScreen(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.OpenScreen(d, control: true); }
    private void OnSyncNow(object sender, RoutedEventArgs e) => _model.SyncNow();
    private void OnCancelQueue(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.CancelQueue(d); }
    private void OnGuestOn(object sender, RoutedEventArgs e) => _model.SetGuestMode(true);
    private void OnGuestOff(object sender, RoutedEventArgs e) => _model.SetGuestMode(false);
    private void OnOpenSync(object sender, RoutedEventArgs e) => _model.OpenSyncFolder();
    private void OnClearHistory(object sender, RoutedEventArgs e) => _model.ClearHistory();

    private void OnHistoryItem(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is ClipItemVM item) _model.CopyFromHistory(item);
    }

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TransferVM t) _model.Reveal(t);
    }

    private void OnSendFiles(object sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } device) return;
        if (_model.HasPendingFiles)
        {
            _model.SendPending(device);
            return;
        }
        var dialog = new OpenFileDialog { Multiselect = true, Title = $"Wyślij do: {device.Name}" };
        _keepOpen = true;
        try
        {
            if (dialog.ShowDialog(this) == true) _model.SendFiles(dialog.FileNames, device);
        }
        finally
        {
            _keepOpen = false;
        }
    }

    private void OnMore(object sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } device || sender is not Button button) return;
        var menu = new ContextMenu();
        var folder = new MenuItem { Header = "Wyślij folder…", Icon = "\uE8B7" };
        folder.Click += (_, _) =>
        {
            var dialog = new OpenFolderDialog { Title = $"Wyślij folder do: {device.Name}", Multiselect = true };
            _keepOpen = true;
            try
            {
                if (dialog.ShowDialog(this) == true) _model.SendFiles(dialog.FolderNames, device);
            }
            finally
            {
                _keepOpen = false;
            }
        };
        var view = new MenuItem { Header = "Pokaż ekran (tylko podgląd)", Icon = "\uE7B3" };
        view.Click += (_, _) => _model.OpenScreen(device, control: false);
        var control = new MenuItem { Header = "Pokaż ekran i steruj", Icon = "\uE7F4" };
        control.Click += (_, _) => _model.OpenScreen(device, control: true);
        var sync = new MenuItem { Header = _model.SyncPeerId == device.Id ? "Wyłącz synchronizację folderu" : "Synchronizuj folder Ferry Sync", Icon = "\uE895" };
        sync.Click += (_, _) => _model.SyncPeerId = _model.SyncPeerId == device.Id ? null : device.Id;
        var shared = new MenuItem { Header = _model.KvmPeerId == device.Id ? "Wyłącz wspólną mysz" : "Wspólna mysz i klawiatura", Icon = "\uE962" };
        shared.Click += (_, _) => _model.KvmPeerId = _model.KvmPeerId == device.Id ? null : device.Id;
        var forget = new MenuItem { Header = "Zapomnij to urządzenie", Icon = "\uE74D" };
        forget.Click += (_, _) => _model.Forget(device);
        menu.Items.Add(folder);
        menu.Items.Add(view);
        menu.Items.Add(control);
        var pull = new MenuItem { Header = "Pobierz schowek z tego komputera", Icon = "" };
        pull.Click += async (_, _) =>
        {
            device.Error = await _model.PullClipboardAsync(device, paste: false) ?? "";
        };
        menu.Items.Add(pull);
        menu.Items.Add(new Separator());
        menu.Items.Add(sync);
        menu.Items.Add(shared);
        menu.Items.Add(new Separator());
        if (device.ManualHost is { } manual)
        {
            var clear = new MenuItem { Header = $"Usuń stały adres ({manual})", Icon = "" };
            clear.Click += (_, _) => _model.ClearManualAddress(device);
            menu.Items.Add(clear);
        }
        menu.Items.Add(forget);
        menu.PlacementTarget = button;
        menu.IsOpen = true;
    }

    // ------------------------------------------------------------------ przeciąganie plików na urządzenie

    private void OnDragEnter(object sender, DragEventArgs e)
    {
        var ok = e.Data.GetDataPresent(DataFormats.FileDrop) && DeviceOf(sender) is { } d && (d.Paired || d.AcceptsGuests);
        e.Effects = ok ? DragDropEffects.Copy : DragDropEffects.None;
        if (ok && sender is Border border)
        {
            border.BorderBrush = (System.Windows.Media.Brush)FindResource("Accent");
            border.Background = (System.Windows.Media.Brush)FindResource("AccentSoft");
        }
        e.Handled = true;
    }

    private void OnDragLeave(object sender, DragEventArgs e) => ResetCard(sender);

    private void OnDrop(object sender, DragEventArgs e)
    {
        ResetCard(sender);
        if (DeviceOf(sender) is { } device && (device.Paired || device.AcceptsGuests) && e.Data.GetData(DataFormats.FileDrop) is string[] files)
            _model.SendFiles(files, device);
    }

    private void ResetCard(object sender)
    {
        if (sender is not Border border) return;
        // Wracamy do wartości ze stylu (z podświetleniem po najechaniu).
        border.ClearValue(Border.BorderBrushProperty);
        border.ClearValue(Border.BackgroundProperty);
    }

    // ------------------------------------------------------------------ adres IP

    private void OnShowManual(object sender, RoutedEventArgs e)
    {
        ManualLink.Visibility = Visibility.Collapsed;
        ManualPanel.Visibility = Visibility.Visible;
        ManualAddress.Focus();
    }

    private void OnManualPair(object sender, RoutedEventArgs e)
    {
        _model.Pair(ManualAddress.Text);
        ManualAddress.Text = "";
        ManualPanel.Visibility = Visibility.Collapsed;
        ManualLink.Visibility = Visibility.Visible;
    }

    private void OnManualKey(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter) OnManualPair(sender, e);
        if (e.Key == Key.Escape) Hide();
    }
}
