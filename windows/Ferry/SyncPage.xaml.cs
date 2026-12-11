using System.IO;
using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Wiersz w sekcji Ferry Sync: komputer albo grupa z przełącznikiem i stanem.</summary>
public sealed class SyncRowVM(string key, string name, string glyph, string folder, SyncStateVM state, Func<bool> get, Action<bool> set, Action open) : Observable
{
    public string Key { get; } = key;
    public string Name { get; } = name;
    public string Glyph { get; } = glyph;
    public string Folder { get; } = folder;
    public SyncStateVM State { get; } = state;
    public Action Open { get; } = open;

    public bool Enabled
    {
        get => get();
        set { set(value); Raise(nameof(Enabled)); }
    }
}

/// <summary>Sekcja „Ferry Sync”: wybór komputerów (każdy w swoim folderze), stan, foldery grup.</summary>
public partial class SyncPage : UserControl
{
    private readonly AppModel _model;

    public SyncPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        Reload();
        model.Store.Changed += OnChanged;
        model.GroupsChanged += Reload;
        Unloaded += (_, _) => { model.Store.Changed -= OnChanged; model.GroupsChanged -= Reload; };
    }

    private void OnChanged() => Dispatcher.BeginInvoke(Reload);

    private void Reload()
    {
        var m = _model;
        var rows = m.Store.All.Select(peer => new SyncRowVM(peer.Id, m.Devices.FirstOrDefault(d => d.Id == peer.Id)?.Name ?? peer.Name,
            peer.Platform == "windows" ? "" : "", Path.Combine(m.SyncRoot, m.SyncFolderName(peer.Id)), m.SyncState(peer.Id),
            () => m.IsSyncing(peer.Id), on => m.SetSync(peer.Id, on), () => m.OpenSyncFolder(peer.Id))).ToList();
        Rows.ItemsSource = rows;
        NoPaired.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        var groups = m.Groups.Select(g => new SyncRowVM("group:" + g.Id, $"Grupa „{g.Name}”", "",
            m.GroupSyncFolder(g.Id)?.Root ?? "", m.SyncState("group:" + g.Id),
            () => m.IsGroupSyncing(g.Id), on => m.SetGroupSync(g, on), () => m.OpenGroupSyncFolder(g))).ToList();
        GroupRows.ItemsSource = groups;
        GroupBlock.Visibility = groups.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OnOpen(object sender, RoutedEventArgs e) => ((sender as FrameworkElement)?.DataContext as SyncRowVM)?.Open();
    private void OnOpenRoot(object sender, RoutedEventArgs e) => _model.OpenSyncFolder();
    private void OnSyncNow(object sender, RoutedEventArgs e) => _model.SyncNow();
}
