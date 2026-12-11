using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace Ferry;

/// <summary>Okienko nad zasobnikiem: urządzenia, upuszczanie plików, przesyłanie. Historia, Telefon i Ustawienia
/// otwierają sekcje głównego okna (jak menu w pasku na Macu).</summary>
public partial class MainWindow : Window
{
    private readonly AppModel _model;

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
    private void OnSettings(object sender, RoutedEventArgs e) => Open("settings");
    private void OnHistory(object sender, RoutedEventArgs e) => Open("transfers");
    private void OnPhone(object sender, RoutedEventArgs e) => Open("phone");
    private void OnQuit(object sender, RoutedEventArgs e) => QuitRequested?.Invoke();
    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();
    private void OnCancelPending(object sender, RoutedEventArgs e) => _model.PendingFiles = [];
    private void OnClearTransfers(object sender, RoutedEventArgs e) => _model.ClearFinished();
    private void OnSyncNow(object sender, RoutedEventArgs e) => _model.SyncNow();
    private void OnGuestOff(object sender, RoutedEventArgs e) => _model.SetGuestMode(false);
    private void OnOpenSync(object sender, RoutedEventArgs e) => Open("sync");
    private void OnClearHistory(object sender, RoutedEventArgs e) => _model.ClearHistory();

    private void OnHistoryItem(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is ClipItemVM item) _model.CopyFromHistory(item);
    }

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TransferVM t) _model.Reveal(t);
    }
}
