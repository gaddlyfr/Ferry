using System.Windows;
using System.Windows.Controls;

namespace Ferry;

public partial class SettingsPage : UserControl
{
    private readonly AppModel _model;

    public SettingsPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        NameBox.Text = model.Settings.DeviceName;
        var addresses = string.Join(", ", model.LocalAddresses);
        Addresses.Text = addresses.Length > 0 ? $"Adres w sieci: {addresses}" : "";
        FolderText.Text = $"Pliki trafiają do: {model.Downloads}";
        AutostartBox.IsChecked = Autostart.IsEnabled;
        SendToBox.IsChecked = SendTo.IsInstalled;
        UpdatesBox.IsChecked = model.Settings.CheckUpdates;
        AutoInstallBox.IsChecked = model.Settings.AutoInstallUpdates;
        ShowUpdateStatus();
        RefreshPaired();
        SyncFolderText.Text = $"Folder: {model.SyncRoot}";
        H264Status.Text = $"Wideo H.264 (płynny podgląd): {WindowsH264.Status}. Kopia ekranu: {ScreenCapturer.Method}. Wersja Ferry {Updates.CurrentLabel}.";
        foreach (ComboBoxItem item in EdgeCombo.Items)
            if ((string)item.Tag == model.KvmEdge) EdgeCombo.SelectedItem = item;
        _loaded = true;
        model.Store.Changed += OnStoreChanged;
        Unloaded += (_, _) => model.Store.Changed -= OnStoreChanged;
    }

    private void OnStoreChanged() => Dispatcher.BeginInvoke(RefreshPaired);

    private bool _loaded;

    private void RefreshPaired()
    {
        var paired = _model.Devices.Where(d => d.Paired).ToList();
        PairedList.ItemsSource = paired;
        NoPaired.Visibility = paired.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        var wasLoaded = _loaded;
        _loaded = false;
        Fill(KvmCombo, paired, _model.KvmPeerId);
        _loaded = wasLoaded;
    }

    /// <summary>„Wyłączone” + sparowane urządzenia; Tag = id.</summary>
    private static void Fill(ComboBox combo, List<DeviceVM> devices, string? selected)
    {
        combo.Items.Clear();
        combo.Items.Add(new ComboBoxItem { Content = "Wyłączone", Tag = null });
        foreach (var d in devices) combo.Items.Add(new ComboBoxItem { Content = d.Name, Tag = d.Id });
        combo.SelectedItem = combo.Items.Cast<ComboBoxItem>().FirstOrDefault(i => (string?)i.Tag == selected) ?? combo.Items[0];
    }

    private static DeviceVM? DeviceOf(object sender) => (sender as FrameworkElement)?.DataContext as DeviceVM;

    private void OnConnect(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.Connect(d); }
    private void OnDisconnect(object sender, RoutedEventArgs e) { if (DeviceOf(sender) is { } d) _model.Disconnect(d); }

    private void OnAutoConnect(object sender, RoutedEventArgs e)
    {
        if (DeviceOf(sender) is { } d && sender is CheckBox box) _model.SetAutoConnect(d, box.IsChecked == true);
    }

    /// <summary>Ekran powitalny w głównym oknie.</summary>
    private void OnShowWelcome(object sender, RoutedEventArgs e)
    {
        _model.WelcomeDone = false;
        (Window.GetWindow(this) as AppWindow)?.ShowWelcome();
    }

    private void OnKvmChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loaded && KvmCombo.SelectedItem is ComboBoxItem item) _model.KvmPeerId = (string?)item.Tag;
    }

    private void OnEdgeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_loaded || EdgeCombo.SelectedItem is not ComboBoxItem item || (string)item.Tag == _model.KvmEdge && !_model.HasCustomKvmLayout) return;
        // Ręczny wybór krawędzi = cała krawędź pulpitu (bez własnego układu).
        _model.SaveKvmLayout(null);
        _model.KvmEdge = (string)item.Tag;
        LayoutText.Text = _model.KvmLayoutText;
    }

    /// <summary>Edytor układu ekranów (wymaga wybranego komputera — jego proporcje i nazwa).</summary>
    private void OnLayout(object sender, RoutedEventArgs e)
    {
        var device = _model.Devices.FirstOrDefault(d => d.Id == _model.KvmPeerId) ?? _model.Devices.FirstOrDefault(d => d.Paired);
        if (device == null) return;
        var window = new LayoutWindow(_model, device) { Owner = Window.GetWindow(this) };
        window.ShowDialog();
        LayoutText.Text = _model.KvmLayoutText;
        _loaded = false;
        foreach (ComboBoxItem item in EdgeCombo.Items)
            if ((string)item.Tag == _model.KvmEdge) EdgeCombo.SelectedItem = item;
        _loaded = true;
    }

    private void OnOpenSync(object sender, RoutedEventArgs e) => _model.OpenSyncFolder();

    private void OnNameChanged(object sender, RoutedEventArgs e)
    {
        var name = NameBox.Text.Trim();
        if (name.Length == 0 || name == _model.Settings.DeviceName) return;
        _model.Settings.DeviceName = name.Length > 64 ? name[..64] : name;
        _model.Settings.Save();
    }

    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();

    private void OnForget(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is DeviceVM device) _model.Forget(device);
        RefreshPaired();
    }

    private void OnAutostart(object sender, RoutedEventArgs e) => Autostart.Set(AutostartBox.IsChecked == true);

    private void OnSendTo(object sender, RoutedEventArgs e)
    {
        try
        {
            SendTo.Set(SendToBox.IsChecked == true);
        }
        catch (Exception ex)
        {
            MessageBox.Show(Window.GetWindow(this), $"Nie udało się zmienić menu „Wyślij do”: {ex.Message}", "Ferry");
            SendToBox.IsChecked = SendTo.IsInstalled;
        }
    }

    private void OnUpdatesToggle(object sender, RoutedEventArgs e)
    {
        _model.Settings.CheckUpdates = UpdatesBox.IsChecked == true;
        _model.Settings.Save();
    }

    private async void OnCheckUpdates(object sender, RoutedEventArgs e)
    {
        UpdateStatus.Text = "Sprawdzam…";
        var ok = await Updates.CheckAsync();
        if (!ok) UpdateStatus.Text = "Nie udało się sprawdzić aktualizacji.";
        else ShowUpdateStatus();
    }

    private void ShowUpdateStatus()
    {
        UpdateStatus.Text = Updates.Available is { } v
            ? $"Dostępna wersja {v} (masz {Updates.CurrentLabel})."
            : $"Wersja {Updates.CurrentLabel}";
        DownloadButton.Visibility = Updates.Available != null ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnAutoInstallToggle(object sender, RoutedEventArgs e)
    {
        _model.Settings.AutoInstallUpdates = AutoInstallBox.IsChecked == true;
        _model.Settings.Save();
    }

    private async void OnDownload(object sender, RoutedEventArgs e)
    {
        if (!Updates.CanInstall)
        {
            Updates.OpenPage();
            return;
        }
        DownloadButton.IsEnabled = false;
        UpdateStatus.Text = "Pobieram nową wersję…";
        await ((App)Application.Current).InstallUpdateAsync();
        DownloadButton.IsEnabled = true;
        ShowUpdateStatus();
    }
}
