using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Ferry.Core;
using Microsoft.Win32;

namespace Ferry;

/// <summary>Sekcja „Sieć” (jak NetworkView.swift): ten komputer w środku jak słońce, komputery wokół w swoich kolorach,
/// wspólne foldery, pliki z historii, grupy; panel z przełącznikami, szczegółami klikniętej kulki i legendą.</summary>
public partial class NetworkPage : UserControl
{
    private readonly AppModel _model;
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(2) };
    private IReadOnlyList<NetworkGraph.SyncFolderInfo> _folders = [];
    private NetworkGraph _graph = NetworkGraph.Build("", [], [], []);
    private string? _selected;
    private DateTime _foldersAt = DateTime.MinValue;
    private string _signature = "";

    public NetworkPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        var s = model.Settings;
        ShowSync.IsChecked = s.GraphShowSync;
        ShowHistory.IsChecked = s.GraphShowHistory;
        ShowGroups.IsChecked = s.GraphShowGroups;
        Spin.IsChecked = s.GraphSpin;
        Canvas.Spinning = s.GraphSpin;
        Canvas.Selected += id => { _selected = id; ShowDetail(); };
        _timer.Tick += (_, _) => Rebuild();
        model.TransferLog.Changed += OnChanged;
        model.GroupsChanged += OnChanged;
        Loaded += (_, _) => { _timer.Start(); Rebuild(force: true); };
        Unloaded += (_, _) =>
        {
            _timer.Stop();
            model.TransferLog.Changed -= OnChanged;
            model.GroupsChanged -= OnChanged;
        };
    }

    private void OnChanged() => Dispatcher.BeginInvoke(() => Rebuild(force: true));

    private void OnToggle(object sender, RoutedEventArgs e)
    {
        var s = _model.Settings;
        s.GraphShowSync = ShowSync.IsChecked == true;
        s.GraphShowHistory = ShowHistory.IsChecked == true;
        s.GraphShowGroups = ShowGroups.IsChecked == true;
        s.GraphSpin = Spin.IsChecked == true;
        s.Save();
        Canvas.Spinning = s.GraphSpin;
        Rebuild(force: true);
    }

    /// <summary>Listy plików folderów Ferry Sync — co 10 s, bez liczenia sum, w tle.</summary>
    private void RefreshFolders()
    {
        if (DateTime.UtcNow - _foldersAt < TimeSpan.FromSeconds(10)) return;
        _foldersAt = DateTime.UtcNow;
        var m = _model;
        var wanted = m.SyncPeerIds.Select(id => (Key: id, Name: m.SyncFolderName(id), Root: m.SyncFolderOf(id).Root, Group: (string?)null))
            .Concat(m.Groups.Where(g => m.IsGroupSyncing(g.Id)).Select(g => (Key: "group:" + g.Id, Name: m.SyncFolderName("group:" + g.Id, g.Name),
                Root: m.GroupSyncFolder(g.Id)!.Root, Group: (string?)g.Id))).ToList();
        _ = Task.Run(() => wanted.Select(f => new NetworkGraph.SyncFolderInfo(f.Key, f.Name, f.Root, AppModel.ListFiles(f.Root), f.Group)).ToList())
            .ContinueWith(t => Dispatcher.BeginInvoke(() => { _folders = t.Result; Rebuild(force: true); }), TaskScheduler.Default);
    }

    private void Rebuild(bool force = false)
    {
        RefreshFolders();
        var m = _model;
        var s = m.Settings;
        // Kolory komputerów na stałe (nowy komputer nie przestawia innych).
        var groups = m.Groups.Select(g => new NetworkGraph.GroupInfo(g.Id, g.Name,
            m.Members(g).Where(x => !x.IsMe).Select(x => x.Id).ToList(), g.Locked)).ToList();
        var graph = NetworkGraph.Build(m.DeviceName,
            m.Devices.Select(d => new GraphDevice(d.Id, d.Name, d.Platform, d.Paired, d.Online)),
            _folders,
            m.TransferLog.All.Select(h => new GraphHistory(h.Date, h.PeerId, h.PeerName, h.Incoming, h.Ok, h.Paths, h.GroupId)),
            groups, s.GraphShowSync, s.GraphShowHistory, s.GraphShowGroups, s.GraphDeviceColors, s.GraphColorSlots);
        foreach (var (id, slot) in graph.ColorSlots)
            if (!s.GraphColorSlots.ContainsKey(id)) { s.GraphColorSlots[id] = slot; s.Save(); }
        // Przebudowa tylko, gdy coś się zmieniło (inaczej układ dostawałby „kopnięcie” co 2 s).
        var signature = string.Join("|", graph.Nodes.Select(n => $"{n.Id}:{GraphPalette.Hex(n, graph)}:{n.Label}"));
        if (force || signature != _signature)
        {
            _signature = signature;
            _graph = graph;
            Canvas.SetGraph(graph);
            Canvas.Select(_selected);
            ShowLegend();
            ShowDetail();
        }
        Canvas.SetActive(m.Transfers.Where(t => t.Running && t.PeerId != null).GroupBy(t => t.PeerId!).ToDictionary(g => g.Key, g => g.First().Incoming));
        Counts.Text = $"{graph.DeviceCount} urządzeń · {graph.FileCount} plików";
        EmptyHint.Visibility = graph.DeviceCount == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    // ------------------------------------------------------------------ legenda

    private static SolidColorBrush BrushOf(int hex) => new(Color.FromRgb((byte)(hex >> 16), (byte)(hex >> 8), (byte)hex));

    private UIElement LegendRow(int hex, string text, string? select = null)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 3, 0, 3) };
        row.Children.Add(new Ellipse
        {
            Width = 11, Height = 11, Fill = BrushOf(hex), VerticalAlignment = VerticalAlignment.Center,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { Color = BrushOf(hex).Color, BlurRadius = 8, ShadowDepth = 0, Opacity = 0.9 },
        });
        row.Children.Add(new TextBlock { Text = text, Margin = new Thickness(10, 0, 0, 0), FontSize = 12, VerticalAlignment = VerticalAlignment.Center,
            Foreground = (Brush)FindResource("Text") });
        if (select == null) return row;
        // Klik w komputer w legendzie = jego szczegóły (tam też zmiana koloru).
        var button = new Button { Style = (Style)FindResource("LinkButton"), Content = row, ToolTip = "Szczegóły i kolor komputera", HorizontalAlignment = HorizontalAlignment.Left };
        button.Click += (_, _) => { _selected = select; Canvas.Select(select); ShowDetail(); };
        return button;
    }

    private void ShowLegend()
    {
        Legend.Children.Clear();
        var colors = _model.Settings.GraphDeviceColors;
        Legend.Children.Add(LegendRow(colors.TryGetValue(GraphPalette.MeKey, out var me) ? me : GraphPalette.Me, "Ten komputer", "me"));
        foreach (var node in _graph.Nodes.Where(n => n.Kind == GraphKind.Device))
            Legend.Children.Add(LegendRow(GraphPalette.Hex(node, _graph), node.Label, node.Id));
        Legend.Children.Add(LegendRow(GraphPalette.Folder, "Wspólny folder"));
        if (_graph.GroupCount > 0) Legend.Children.Add(LegendRow(GraphPalette.Group, "Grupa"));
        Legend.Children.Add(LegendRow(GraphPalette.Packet, "Przesyłanie w toku"));
        Legend.Children.Add(LegendRow(GraphPalette.OfflineGray, "Poza siecią (ostatnio znane pliki)"));
    }

    // ------------------------------------------------------------------ szczegóły klikniętej kulki

    private Button Action(string text, string glyph, Action click, bool accent = false)
    {
        var button = new Button
        {
            Style = (Style)FindResource(accent ? "AccentButton" : "PlainButton"), Padding = new Thickness(12, 6, 12, 6),
            Margin = new Thickness(0, 6, 0, 0), HorizontalAlignment = HorizontalAlignment.Left,
            Content = new TextBlock
            {
                Inlines =
                {
                    new System.Windows.Documents.Run(glyph) { FontFamily = (FontFamily)FindResource("Icons"), BaselineAlignment = BaselineAlignment.Center },
                    new System.Windows.Documents.Run("  " + text),
                },
            },
        };
        button.Click += (_, _) => click();
        return button;
    }

    private TextBlock Small(string text, Brush? color = null) =>
        new() { Text = text, FontSize = 12, Foreground = color ?? (Brush)FindResource("TextDim"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 0) };

    private void ShowDetail()
    {
        Detail.Children.Clear();
        var node = _selected == null ? null : _graph.Nodes.FirstOrDefault(n => n.Id == _selected);
        DetailHint.Visibility = node == null ? Visibility.Visible : Visibility.Collapsed;
        if (node == null) return;
        var hex = GraphPalette.Hex(node, _graph);
        var device = node.DeviceId == null ? null : _model.Devices.FirstOrDefault(d => d.Id == node.DeviceId);

        var header = new Grid();
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition());
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(new Ellipse
        {
            Width = 16, Height = 16, Fill = BrushOf(hex), Margin = new Thickness(0, 2, 10, 0), VerticalAlignment = VerticalAlignment.Top,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { Color = BrushOf(hex).Color, BlurRadius = 10, ShadowDepth = 0 },
        });
        var titles = new StackPanel();
        titles.Children.Add(new TextBlock { Text = node.Label, FontWeight = FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap });
        titles.Children.Add(Small(KindText(node, device)));
        Grid.SetColumn(titles, 1);
        header.Children.Add(titles);
        var close = new Button { Style = (Style)FindResource("IconButton"), Content = "", ToolTip = "Odznacz", Width = 26, Height = 26, FontSize = 11 };
        close.Click += (_, _) => { _selected = null; Canvas.Select(null); ShowDetail(); };
        Grid.SetColumn(close, 2);
        header.Children.Add(close);
        Detail.Children.Add(header);

        if (node.Kind == GraphKind.Folder && !node.Top) Detail.Children.Add(Small($"Plików w środku: {node.ItemCount}"));
        if (node.Size > 0) Detail.Children.Add(Small(TransferVM.FormatBytes(node.Size)));
        if (node.Date is { } date) Detail.Children.Add(Small(date.ToLocalTime().ToString("d MMM, HH:mm")));
        if (node.Kind == GraphKind.Device && device is { HasStatusLine: true }) Detail.Children.Add(Small(device.StatusLine));

        switch (node.Kind)
        {
            case GraphKind.SyncFile or GraphKind.Received or GraphKind.Sent:
                if (node.Path is { } path && File.Exists(path))
                {
                    Detail.Children.Add(Action("Otwórz", "", () => Shell(path)));
                    Detail.Children.Add(Action("Pokaż w Eksploratorze", "", () => KnownFolders.Reveal(path)));
                }
                else Detail.Children.Add(Small("Tego pliku nie ma już w tym miejscu na dysku."));
                break;
            case GraphKind.Folder when node.Path is { } folder:
                Detail.Children.Add(Action("Otwórz folder", "", () => { Directory.CreateDirectory(folder); KnownFolders.Open(folder); }));
                break;
            case GraphKind.Device:
                ColorChooser(node, hex);
                if (device is { Paired: true, Disconnected: true })
                    Detail.Children.Add(Action("Połącz", "", () => _model.Connect(device), accent: true));
                else if (device is { Paired: true })
                {
                    Detail.Children.Add(Action("Rozłącz (bez zapominania)", "", () => _model.Disconnect(device)));
                    Detail.Children.Add(Action("Wyślij pliki…", "", () => Choose(paths => _model.SendFiles(paths, device))));
                    if (device.Online)
                    {
                        Detail.Children.Add(Action("Podgląd ekranu", "", () => _model.OpenScreen(device, control: false)));
                        Detail.Children.Add(Action("Steruj", "", () => _model.OpenScreen(device, control: true)));
                    }
                }
                break;
            case GraphKind.Me:
                ColorChooser(node, hex);
                Detail.Children.Add(Action("Folder Ferry", "", _model.OpenDownloads));
                break;
            case GraphKind.Group when node.GroupId is { } groupId:
                foreach (var streamer in _model.Streamers(groupId))
                    Detail.Children.Add(Action($"Oglądaj: {streamer.Name}", "", () => _model.OpenScreen(streamer, control: false), accent: true));
                if (_model.Group(groupId) is { } group)
                    Detail.Children.Add(Action("Wyślij pliki do grupy…", "", () => Choose(paths => _model.SendFilesToGroup(paths, group))));
                Detail.Children.Add(Action("Pokaż w Grupach", "", () => (Window.GetWindow(this) as AppWindow)?.Select("groups")));
                break;
        }
    }

    private string KindText(GraphNode node, DeviceVM? device)
    {
        var name = device?.Name ?? "";
        if (node.GroupId is { } groupId && node.Kind != GraphKind.Group)
        {
            var group = _model.Group(groupId)?.Name ?? "";
            switch (node.Kind)
            {
                case GraphKind.Received: return $"Odebrany w grupie „{group}” od: {name}";
                case GraphKind.Sent: return $"Wysłany do grupy „{group}”";
                case GraphKind.Folder when node.Top: return $"Wspólny folder grupy „{group}”";
                case GraphKind.Folder: return "Podfolder wspólnego folderu grupy";
                case GraphKind.SyncFile: return $"We wspólnym folderze grupy „{group}”";
            }
        }
        switch (node.Kind)
        {
            case GraphKind.Me: return "Ten komputer";
            case GraphKind.Device:
                if (node.Platform.Length == 0) return "Znany z historii przesyłek (nie jest już sparowany)";
                var system = node.Platform == "windows" ? "Windows" : "Mac";
                if (!node.Paired) return $"{system} · niesparowany";
                if (device is { Disconnected: true, PeerQuit: true }) return $"{system} · Ferry wyłączony";
                if (device is { Disconnected: true, PausedByPeer: true }) return $"{system} · rozłączył ten komputer";
                if (device is { Disconnected: true }) return $"{system} · rozłączony";
                return node.Online ? $"{system} · w sieci" : $"{system} · poza siecią";
            case GraphKind.Folder when node.Top: return $"Wspólny folder z: {name}";
            case GraphKind.Folder: return "Podfolder wspólnego folderu";
            case GraphKind.SyncFile: return $"We wspólnym folderze z: {name}";
            case GraphKind.Received: return $"Odebrany od: {name}";
            case GraphKind.Sent: return $"Wysłany do: {name}";
            case GraphKind.Group: return $"Grupa · {node.ItemCount} w grupie" + (node.Locked ? " · zablokowana" : "");
            default: return "";
        }
    }

    /// <summary>Kolor komputera (i jego plików) albo tego komputera: gotowe kolory, własny i „Przywróć domyślny”.</summary>
    private void ColorChooser(GraphNode node, int current)
    {
        var key = node.Kind == GraphKind.Me ? GraphPalette.MeKey : node.DeviceId;
        if (key == null) return;
        Detail.Children.Add(new TextBlock { Text = "KOLOR", Style = (Style)FindResource("SectionLabel"), Margin = new Thickness(0, 12, 0, 6) });
        var row = new WrapPanel();
        var options = node.Kind == GraphKind.Me ? new[] { GraphPalette.Me }.Concat(GraphPalette.Devices.Take(7)) : GraphPalette.Devices;
        foreach (var option in options)
        {
            var swatch = new Button
            {
                Width = 22, Height = 22, Margin = new Thickness(0, 0, 6, 6), Cursor = System.Windows.Input.Cursors.Hand, ToolTip = "Ustaw ten kolor",
                Template = SwatchTemplate(option, option == current),
            };
            swatch.Click += (_, _) => SetColor(key, option);
            row.Children.Add(swatch);
        }
        var custom = new Button { Style = (Style)FindResource("IconButton"), Content = "", ToolTip = "Własny kolor", Width = 26, Height = 22, Margin = new Thickness(0, 0, 0, 6) };
        custom.Click += (_, _) =>
        {
            using var dialog = new System.Windows.Forms.ColorDialog { FullOpen = true, Color = System.Drawing.Color.FromArgb(current) };
            if (dialog.ShowDialog() == System.Windows.Forms.DialogResult.OK) SetColor(key, dialog.Color.ToArgb() & 0xFFFFFF);
        };
        row.Children.Add(custom);
        Detail.Children.Add(row);
        if (_model.Settings.GraphDeviceColors.ContainsKey(key))
        {
            var reset = new Button { Style = (Style)FindResource("LinkButton"), HorizontalAlignment = HorizontalAlignment.Left,
                Content = new TextBlock { Text = "Przywróć domyślny", Foreground = (Brush)FindResource("AccentLight"), FontSize = 12 } };
            reset.Click += (_, _) => SetColor(key, null);
            Detail.Children.Add(reset);
        }
    }

    private static ControlTemplate SwatchTemplate(int hex, bool selected)
    {
        var template = new ControlTemplate(typeof(Button));
        var ellipse = new FrameworkElementFactory(typeof(Ellipse));
        ellipse.SetValue(Shape.FillProperty, BrushOf(hex));
        ellipse.SetValue(Shape.StrokeProperty, Brushes.White);
        ellipse.SetValue(Shape.StrokeThicknessProperty, selected ? 2.0 : 0.0);
        template.VisualTree = ellipse;
        return template;
    }

    private void SetColor(string key, int? hex)
    {
        var colors = _model.Settings.GraphDeviceColors;
        if (hex is { } value) colors[key] = value; else colors.Remove(key);
        _model.Settings.Save();
        Rebuild(force: true);
    }

    private void Choose(Action<string[]> send)
    {
        var dialog = new OpenFileDialog { Multiselect = true, Title = "Wyślij pliki" };
        if (dialog.ShowDialog(Window.GetWindow(this)) == true && dialog.FileNames.Length > 0) send(dialog.FileNames);
    }

    private static void Shell(string path)
    {
        try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(path) { UseShellExecute = true }); } catch (Exception) { }
    }
}
