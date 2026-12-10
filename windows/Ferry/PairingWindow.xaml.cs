using System.Windows;
using Ferry.Core;

namespace Ferry;

/// <summary>Okno z kodem parowania. Wynik: decyzja użytkownika (zamknięcie okna = „nie”).</summary>
public partial class PairingWindow : Window
{
    private readonly TaskCompletionSource<bool> _decision = new(TaskCreationOptions.RunContinuationsAsynchronously);

    public string PeerId { get; }
    public Task<bool> Decision => _decision.Task;

    public PairingWindow(PairingRequest request)
    {
        InitializeComponent();
        WindowTheme.Apply(this);
        PeerId = request.PeerId;
        Glyph.Text = request.Platform == "windows" ? "" : "";
        Heading.Text = request.Incoming ? $"{request.Name} chce się połączyć" : $"Parowanie z: {request.Name}";
        Code.Text = FerryCrypto.FormatCode(request.Code);
        Closed += (_, _) => _decision.TrySetResult(false);
        // Druga strona odrzuciła albo przerwała — zamykamy bez pytania.
        request.Cancelled.Register(() => Dispatcher.BeginInvoke(Close));
    }

    private void OnAccept(object sender, RoutedEventArgs e)
    {
        Buttons.Visibility = Visibility.Collapsed;
        Waiting.Visibility = Visibility.Visible;
        _decision.TrySetResult(true);
    }

    private void OnDecline(object sender, RoutedEventArgs e) => Close();
}
