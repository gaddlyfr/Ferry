using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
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
        var area = SystemParameters.WorkArea;
        Left = area.Right - ActualWidth - 12;
        Top = area.Bottom - ActualHeight - 12;
        Activate();
    }

    public void Toggle()
    {
        if (IsVisible) Hide(); else ShowNearTray();
    }

    private static DeviceVM? DeviceOf(object sender) => (sender as FrameworkElement)?.DataContext as DeviceVM;

    private void OnSettings(object sender, RoutedEventArgs e) => SettingsRequested?.Invoke();
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();
    private void OnCancelPending(object sender, RoutedEventArgs e) => _model.PendingFiles = [];
    private void OnClearTransfers(object sender, RoutedEventArgs e) => _model.ClearFinished();
    private void OnPair(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.Pair(d); }
    private void OnSendClipboard(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.SendClipboard(d); }
    private void OnScreen(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.OpenScreen(d, control: true); }
    private void OnSyncNow(object sender, RoutedEventArgs e) => _model.SyncNow();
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
        var folder = new MenuItem { Header = "Wyślij folder…" };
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
        var view = new MenuItem { Header = "Pokaż ekran (tylko podgląd)" };
        view.Click += (_, _) => _model.OpenScreen(device, control: false);
        var control = new MenuItem { Header = "Pokaż ekran i steruj" };
        control.Click += (_, _) => _model.OpenScreen(device, control: true);
        var sync = new MenuItem { Header = _model.SyncPeerId == device.Id ? "Wyłącz synchronizację folderu" : "Synchronizuj folder Ferry Sync" };
        sync.Click += (_, _) => _model.SyncPeerId = _model.SyncPeerId == device.Id ? null : device.Id;
        var shared = new MenuItem { Header = _model.KvmPeerId == device.Id ? "Wyłącz wspólną mysz" : "Wspólna mysz i klawiatura" };
        shared.Click += (_, _) => _model.KvmPeerId = _model.KvmPeerId == device.Id ? null : device.Id;
        var forget = new MenuItem { Header = "Zapomnij to urządzenie" };
        forget.Click += (_, _) => _model.Forget(device);
        menu.Items.Add(folder);
        menu.Items.Add(view);
        menu.Items.Add(control);
        menu.Items.Add(new Separator());
        menu.Items.Add(sync);
        menu.Items.Add(shared);
        menu.Items.Add(new Separator());
        menu.Items.Add(forget);
        menu.PlacementTarget = button;
        menu.IsOpen = true;
    }

    // ------------------------------------------------------------------ przeciąganie plików na urządzenie

    private void OnDragEnter(object sender, DragEventArgs e)
    {
        var ok = e.Data.GetDataPresent(DataFormats.FileDrop) && DeviceOf(sender)?.Paired == true;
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
        if (DeviceOf(sender) is { Paired: true } device && e.Data.GetData(DataFormats.FileDrop) is string[] files)
            _model.SendFiles(files, device);
    }

    private void ResetCard(object sender)
    {
        if (sender is not Border border) return;
        border.BorderBrush = (System.Windows.Media.Brush)FindResource("Border");
        border.Background = (System.Windows.Media.Brush)FindResource("Surface");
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
