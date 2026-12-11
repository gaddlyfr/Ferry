using System.Windows;
using System.Windows.Controls;

namespace Ferry;

/// <summary>Paski „Akceptuj / Odrzuć” — w oknie Ferry (każda sekcja) i nad zasobnikiem.</summary>
public partial class ApprovalBanners : UserControl
{
    public ApprovalBanners() => InitializeComponent();

    private void Answer(object sender, bool accept)
    {
        if ((sender as FrameworkElement)?.DataContext is ApprovalVM request && DataContext is AppModel model) model.AnswerApproval(request, accept);
    }

    private void OnAccept(object sender, RoutedEventArgs e) => Answer(sender, true);
    private void OnDecline(object sender, RoutedEventArgs e) => Answer(sender, false);
}
