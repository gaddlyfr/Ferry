using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Sekcja „Urządzenia” głównego okna.</summary>
public partial class DevicesPage : UserControl
{
    private readonly AppModel _model;

    public DevicesPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
    }

    private void OnCancelPending(object sender, RoutedEventArgs e) => _model.PendingFiles = [];
    private void OnGuestOff(object sender, RoutedEventArgs e) => _model.SetGuestMode(false);
}
