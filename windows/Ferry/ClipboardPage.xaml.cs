using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Sekcja „Schowek”: przełączniki i cała historia schowka.</summary>
public partial class ClipboardPage : UserControl
{
    private readonly AppModel _model;

    public ClipboardPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        UpdateEmpty();
        model.PropertyChanged += OnModelChanged;
        Unloaded += (_, _) => model.PropertyChanged -= OnModelChanged;
    }

    private void OnModelChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(AppModel.HasHistory)) UpdateEmpty();
    }

    private void UpdateEmpty() => Empty.Visibility = _model.HasHistory ? Visibility.Collapsed : Visibility.Visible;

    private void OnClear(object sender, RoutedEventArgs e) => _model.ClearHistory();

    private void OnItem(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is ClipItemVM item) _model.CopyFromHistory(item);
    }
}
