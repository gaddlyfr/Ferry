using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Sekcja „Przesyłanie”: bieżące przesyłki i cała historia.</summary>
public partial class TransfersPage : UserControl
{
    private readonly AppModel _model;

    public TransfersPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        History.Content = new HistoryPage(model);
    }

    private void OnClearTransfers(object sender, RoutedEventArgs e) => _model.ClearFinished();

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TransferVM t) _model.Reveal(t);
    }
}
