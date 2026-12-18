using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using Microsoft.Win32;

namespace Ferry;

/// <summary>Lista komputerów z „Połącz po adresie IP…” — ta sama w oknie Ferry i nad zasobnikiem (jak SharedSections na Macu).</summary>
public partial class DeviceList : UserControl
{
    public DeviceList() => InitializeComponent();

    /// <summary>Okienko nad zasobnikiem (jak DeviceList(compact:) na Macu): przy komputerze tylko spinacz i „…”,
    /// bez wiersza baterii/procesora, bez „Połącz po adresie IP…” i „Przyjmij od gościa” (są w menu „Więcej” okienka).</summary>
    public static readonly DependencyProperty CompactProperty = DependencyProperty.Register(
        nameof(Compact), typeof(bool), typeof(DeviceList), new PropertyMetadata(false, (d, _) => ((DeviceList)d).ApplyCompact()));

    public bool Compact
    {
        get => (bool)GetValue(CompactProperty);
        set => SetValue(CompactProperty, value);
    }

    private void ApplyCompact()
    {
        ManualLink.Visibility = Compact ? Visibility.Collapsed : Visibility.Visible;
        ManualPanel.Visibility = Visibility.Collapsed;
        if (Compact) GuestLink.Visibility = Visibility.Collapsed;
    }

    private AppModel Model => (AppModel)DataContext;

    /// <summary>Okienko nad zasobnikiem chowa się po utracie fokusu — na czas okna dialogowego ma zostać.</summary>
    public Action<bool>? KeepOpen { get; set; }
    /// <summary>Esc w polu adresu (okienko nad zasobnikiem się chowa).</summary>
    public event Action? EscapePressed;

    private static DeviceVM? DeviceOf(object sender) => (sender as FrameworkElement)?.DataContext as DeviceVM;

    private bool? Dialog(CommonDialog dialog)
    {
        KeepOpen?.Invoke(true);
        try { return dialog.ShowDialog(Window.GetWindow(this)); }
        finally { KeepOpen?.Invoke(false); }
    }

    private void OnGuestOn(object sender, RoutedEventArgs e) => Model.SetGuestMode(true);
    private void OnPair(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) Model.Pair(d); }
    private void OnConnect(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) Model.Connect(d); }
    private void OnSendClipboard(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) Model.SendClipboard(d); }
    private void OnScreen(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) Model.OpenScreen(d, control: true); }
    private void OnCancelQueue(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) Model.CancelQueue(d); }

    private void OnSendFiles(object sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } device) return;
        if (Model.HasPendingFiles)
        {
            Model.SendPending(device);
            return;
        }
        var dialog = new OpenFileDialog { Multiselect = true, Title = $"Wyślij do: {device.Name}" };
        if (Dialog(dialog) == true) Model.SendFiles(dialog.FileNames, device);
    }

    private static MenuItem Item(string header, string icon, Action click, bool? check = null, bool enabled = true)
    {
        var item = new MenuItem { Header = header, Icon = icon, IsEnabled = enabled };
        if (check is { } c) { item.IsCheckable = true; item.IsChecked = c; }
        item.Click += (_, _) => click();
        return item;
    }

    private void OnMore(object sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is not { } device || sender is not Button button) return;
        var model = Model;
        var menu = new ContextMenu();
        if (Compact && device.CanDisconnect)
            menu.Items.Add(Item("Wyślij schowek", "", () => model.SendClipboard(device), enabled: device.Online));
        menu.Items.Add(Item("Wyślij folder…", "", () =>
        {
            var dialog = new OpenFolderDialog { Title = $"Wyślij folder do: {device.Name}", Multiselect = true };
            if (Dialog(dialog) == true) model.SendFiles(dialog.FolderNames, device);
        }));
        if (device.CanDisconnect)
        {
            menu.Items.Add(Item("Pokaż ekran (tylko podgląd)", "", () => model.OpenScreen(device, control: false), enabled: device.Online));
            menu.Items.Add(Item("Pokaż ekran i steruj", "", () => model.OpenScreen(device, control: true), enabled: device.Online));
            menu.Items.Add(Item("Pobierz schowek z tego komputera", "", async () => device.Error = await model.PullClipboardAsync(device, paste: false) ?? ""));
        }
        menu.Items.Add(new Separator());
        menu.Items.Add(Item("Synchronizuj folder Ferry Sync", "", () => model.SetSync(device, !model.IsSyncing(device.Id)), model.IsSyncing(device.Id)));
        menu.Items.Add(Item("Wspólna mysz i klawiatura", "", () => model.KvmPeerId = model.KvmPeerId == device.Id ? null : device.Id, model.KvmPeerId == device.Id));
        menu.Items.Add(new Separator());
        if (device.CanDisconnect) menu.Items.Add(Item("Rozłącz (bez zapominania)", "", () => model.Disconnect(device)));
        else menu.Items.Add(Item("Połącz", "", () => model.Connect(device)));
        menu.Items.Add(Item("Łącz automatycznie", "", () => model.SetAutoConnect(device, !device.AutoConnect), device.AutoConnect));
        if (device.ManualHost is { } manual) menu.Items.Add(Item($"Usuń stały adres ({manual})", "", () => model.ClearManualAddress(device)));
        menu.Items.Add(Item("Zapomnij to urządzenie", "", () => model.Forget(device)));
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
            Model.SendFiles(files, device);
    }

    private static void ResetCard(object sender)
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
        Model.Pair(ManualAddress.Text);
        ManualAddress.Text = "";
        ManualPanel.Visibility = Visibility.Collapsed;
        ManualLink.Visibility = Visibility.Visible;
    }

    private void OnManualKey(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter) OnManualPair(sender, e);
        if (e.Key == Key.Escape) EscapePressed?.Invoke();
    }
}
