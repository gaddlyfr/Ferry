using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Ekran powitalny (jak WelcomePage.swift): sparuj, zapora Windows, Ferry Sync. „Przenieść do Aplikacji” nie dotyczy Windows.</summary>
public partial class WelcomePage : UserControl
{
    private readonly AppModel _model;
    private readonly Action _done;

    public WelcomePage(AppModel model, Action done)
    {
        _model = model;
        _done = done;
        DataContext = model;
        InitializeComponent();
        var addresses = string.Join(", ", model.LocalAddresses);
        Addresses.Text = addresses.Length > 0 ? $"Ten komputer w sieci: {addresses} (do „Połącz po adresie IP” na drugim komputerze)." : "";
        Reload();
        model.Store.Changed += OnChanged;
        Unloaded += (_, _) => model.Store.Changed -= OnChanged;
    }

    private void OnChanged() => Dispatcher.BeginInvoke(Reload);

    private void Reload()
    {
        var m = _model;
        var rows = m.Store.All.Select(peer => new SyncRowVM(peer.Id, peer.Name, "", Path.Combine(m.SyncRoot, m.SyncFolderName(peer.Id)),
            m.SyncState(peer.Id), () => m.IsSyncing(peer.Id), on => m.SetSync(peer.Id, on), () => m.OpenSyncFolder(peer.Id))).ToList();
        SyncRows.ItemsSource = rows;
        SyncHint.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private static void Open(string target)
    {
        try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true }); } catch (Exception) { }
    }

    private void OnFirewall(object sender, RoutedEventArgs e) => Open("ms-settings:windowsdefender");
    private void OnNetwork(object sender, RoutedEventArgs e) => Open("ms-settings:network-wifi");

    private void OnDone(object sender, RoutedEventArgs e)
    {
        _model.WelcomeDone = true;
        _done();
    }
}
