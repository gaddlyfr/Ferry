using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace Ferry;

/// <summary>Okienko nad zasobnikiem (jak okienko z paska menu na Macu 2.3.1): komputery, trwające przesyłanie
/// i stopka „Folder Ferry · Więcej · Zakończ”. Historia, schowek, Ferry Sync, telefon i ustawienia są w głównym oknie.</summary>
public partial class MainWindow : Window
{
    private readonly AppModel _model;
    /// <summary>Trwające i nieudane przesyłanie (najwyżej 3).</summary>
    private readonly ObservableCollection<TransferVM> _active = [];

    /// <summary>Otwórz główne okno na sekcji (null = ostatnio wybrana).</summary>
    public event Action<string?>? WindowRequested;
    public event Action? QuitRequested;

    public MainWindow(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        Deactivated += (_, _) => { if (!_keepOpen) Hide(); };
        DeviceList.KeepOpen = keep => _keepOpen = keep;
        DeviceList.EscapePressed += Hide;
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape) Hide(); };

        ActiveList.ItemsSource = _active;
        foreach (var t in model.Transfers) t.PropertyChanged += OnTransferChanged;
        model.Transfers.CollectionChanged += OnTransfersChanged;
        RefreshActive();
    }

    private void OnTransfersChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (e.OldItems != null) foreach (TransferVM t in e.OldItems) t.PropertyChanged -= OnTransferChanged;
        if (e.NewItems != null) foreach (TransferVM t in e.NewItems) t.PropertyChanged += OnTransferChanged;
        RefreshActive();
    }

    private void OnTransferChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(TransferVM.State)) RefreshActive();
    }

    private void RefreshActive()
    {
        var active = _model.Transfers.Where(t => !t.Finished).Take(3).ToList();
        if (!active.SequenceEqual(_active))
        {
            _active.Clear();
            foreach (var t in active) _active.Add(t);
        }
        ActivePanel.Visibility = _active.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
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

    private void Open(string? section)
    {
        Hide();
        WindowRequested?.Invoke(section);
    }

    private void OnOpenWindow(object sender, RoutedEventArgs e) => Open(null);
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();
    private void OnCancelPending(object sender, RoutedEventArgs e) => _model.PendingFiles = [];
    private void OnGuestOff(object sender, RoutedEventArgs e) => _model.SetGuestMode(false);

    private static MenuItem Item(string header, string icon, Action click, bool? check = null)
    {
        var item = new MenuItem { Header = header, Icon = icon };
        if (check is { } c) { item.IsCheckable = true; item.IsChecked = c; }
        item.Click += (_, _) => click();
        return item;
    }

    /// <summary>Menu „Więcej” (jak na Macu): schowek, gość, sekcje głównego okna i ustawienia.</summary>
    private void OnMore(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        menu.Items.Add(Item("Wspólny schowek", "", () => _model.ClipboardSync = !_model.ClipboardSync, _model.ClipboardSync));
        if (!_model.GuestActive)
            menu.Items.Add(Item("Przyjmij od gościa (10 min)", "", () => _model.SetGuestMode(true)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Item("Historia przesyłania", "", () => Open("transfers")));
        menu.Items.Add(Item("Historia schowka", "", () => Open("clipboard")));
        menu.Items.Add(Item("Ferry Sync", "", () => Open("sync")));
        menu.Items.Add(Item("Telefon", "", () => Open("phone")));
        menu.Items.Add(Item("Połącz po adresie IP…", "", () => Open("devices")));
        menu.Items.Add(new Separator());
        menu.Items.Add(Item("Ustawienia…", "", () => Open("settings")));
        menu.PlacementTarget = MoreButton;
        menu.Placement = System.Windows.Controls.Primitives.PlacementMode.Top;
        menu.IsOpen = true;
    }

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TransferVM t) _model.Reveal(t);
    }
}
