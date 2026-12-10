using System.Windows;

namespace Ferry;

public partial class SettingsWindow : Window
{
    private readonly AppModel _model;

    public SettingsWindow(AppModel model)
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
        ShowUpdateStatus();
        RefreshPaired();
        model.Store.Changed += OnStoreChanged;
        Closed += (_, _) => model.Store.Changed -= OnStoreChanged;
    }

    private void OnStoreChanged() => Dispatcher.BeginInvoke(RefreshPaired);

    private void RefreshPaired()
    {
        var paired = _model.Devices.Where(d => d.Paired).ToList();
        PairedList.ItemsSource = paired;
        NoPaired.Visibility = paired.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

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
            MessageBox.Show(this, $"Nie udało się zmienić menu „Wyślij do”: {ex.Message}", "Ferry");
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

    private void OnDownload(object sender, RoutedEventArgs e) => Updates.OpenPage();
}
