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
        EdgeDelayCombo.SelectedItem = EdgeDelayCombo.Items.Cast<ComboBoxItem>()
            .OrderBy(i => Math.Abs(double.Parse((string)i.Tag, System.Globalization.CultureInfo.InvariantCulture) - model.SharedEdgeDelay)).First();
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
        BuildKvmList(paired);
    }

    private static readonly (string Tag, string Name)[] Edges = [("right", "prawą"), ("left", "lewą"), ("top", "górną"), ("bottom", "dolną")];

    /// <summary>Wspólna mysz: przełącznik przy każdym sparowanym komputerze, a przy włączonym — krawędź i układ ekranów.</summary>
    private void BuildKvmList(List<DeviceVM> paired)
    {
        KvmList.Children.Clear();
        NoKvm.Visibility = paired.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        for (int i = 0; i < paired.Count; i++)
        {
            var device = paired[i];
            if (i > 0) KvmList.Children.Add(new Border { Style = (Style)FindResource("Divider") });
            var on = _model.IsSharing(device.Id);
            var toggle = new CheckBox { Style = (Style)FindResource("Switch"), Content = device.Name, IsChecked = on };
            toggle.Click += (_, _) =>
            {
                _model.SetSharing(device.Id, toggle.IsChecked == true);
                BuildKvmList(_model.Devices.Where(d => d.Paired).ToList());
            };
            KvmList.Children.Add(toggle);
            if (!on) continue;

            var edgeRow = new Grid { Margin = new Thickness(0, 10, 0, 0) };
            edgeRow.ColumnDefinitions.Add(new ColumnDefinition());
            edgeRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            edgeRow.Children.Add(new TextBlock { Text = "Kursor wyjeżdża przez krawędź", Style = (Style)FindResource("Hint"), Margin = new Thickness(0), VerticalAlignment = VerticalAlignment.Center });
            var edge = new ComboBox { MinWidth = 140 };
            foreach (var (tag, name) in Edges) edge.Items.Add(new ComboBoxItem { Content = name, Tag = tag });
            edge.SelectedItem = edge.Items.Cast<ComboBoxItem>().First(c => (string)c.Tag == _model.SharedEdge(device.Id));
            Grid.SetColumn(edge, 1);
            edgeRow.Children.Add(edge);
            KvmList.Children.Add(edgeRow);

            var layoutRow = new Grid { Margin = new Thickness(0, 8, 0, 0) };
            layoutRow.ColumnDefinitions.Add(new ColumnDefinition());
            layoutRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var layoutText = new TextBlock { Text = $"Układ ekranów: {_model.KvmLayoutText(device.Id)}", Style = (Style)FindResource("Hint"), Margin = new Thickness(0), VerticalAlignment = VerticalAlignment.Center };
            layoutRow.Children.Add(layoutText);
            var set = new Button { Style = (Style)FindResource("PlainButton"), Content = "Ustaw…", Padding = new Thickness(12, 5, 12, 5) };
            set.Click += (_, _) =>
            {
                new LayoutWindow(_model, device) { Owner = Window.GetWindow(this) }.ShowDialog();
                BuildKvmList(_model.Devices.Where(d => d.Paired).ToList());
            };
            Grid.SetColumn(set, 1);
            layoutRow.Children.Add(set);
            KvmList.Children.Add(layoutRow);

            edge.SelectionChanged += (_, _) =>
            {
                if (edge.SelectedItem is not ComboBoxItem item || (string)item.Tag == _model.SharedEdge(device.Id) && !_model.HasCustomKvmLayout(device.Id)) return;
                // Ręczny wybór krawędzi = cała krawędź pulpitu (bez własnego układu).
                _model.SetSharedEdge(device.Id, (string)item.Tag);
                layoutText.Text = $"Układ ekranów: {_model.KvmLayoutText(device.Id)}";
            };
        }
    }

    private void OnEdgeDelayChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loaded && EdgeDelayCombo.SelectedItem is ComboBoxItem item)
            _model.SharedEdgeDelay = double.Parse((string)item.Tag, System.Globalization.CultureInfo.InvariantCulture);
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
