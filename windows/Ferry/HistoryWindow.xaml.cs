using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Historia przesyłania: ostatnie 200 wysłanych i odebranych paczek.</summary>
public partial class HistoryWindow : Window
{
    private readonly AppModel _model;

    public HistoryWindow(AppModel model)
    {
        _model = model;
        InitializeComponent();
        WindowTheme.Apply(this);
        model.TransferLog.Changed += Reload;
        Closed += (_, _) => model.TransferLog.Changed -= Reload;
        Reload();
    }

    private void Reload()
    {
        var all = _model.TransferLog.All.ToList();
        List.ItemsSource = all;
        Empty.Visibility = all.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        ListScroll.Visibility = all.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        long sent = all.Where(e => !e.Incoming && e.Ok).Sum(e => e.Bytes), received = all.Where(e => e.Incoming && e.Ok).Sum(e => e.Bytes);
        Summary.Text = all.Count == 0 ? "Wysłane i odebrane pliki"
            : $"Wysłano {TransferVM.FormatBytes(sent)} · odebrano {TransferVM.FormatBytes(received)}";
    }

    private static HistoryEntry? EntryOf(object sender) => (sender as FrameworkElement)?.DataContext as HistoryEntry;

    private void OnResendLoaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button button && EntryOf(sender) is { } entry)
            button.Visibility = _model.CanResend(entry) ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnResend(object sender, RoutedEventArgs e)
    {
        if (EntryOf(sender) is not { } entry) return;
        var error = _model.Resend(entry);
        Message.Text = error ?? "";
        Message.Visibility = error == null ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if (EntryOf(sender) is { } entry) _model.Reveal(entry);
    }

    private void OnClear(object sender, RoutedEventArgs e) => _model.TransferLog.Clear();
}
