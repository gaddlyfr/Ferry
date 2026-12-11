using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace Ferry;

/// <summary>Główne okno Ferry (jak w Sift na Macu): pasek boczny z sekcjami, te same opcje co okienko nad zasobnikiem.
/// Strona jest tworzona przy wejściu i usuwana przy wyjściu — grafika sieci i serwer telefonu nie działają w tle.</summary>
public partial class AppWindow : Window
{
    private readonly AppModel _model;

    public sealed record Section(string Key, string Title, string Glyph, string Group);

    public static readonly Section[] Sections =
    [
        new("devices", "Urządzenia", "", "PRZEGLĄD"),
        new("groups", "Grupy", "", "PRZEGLĄD"),
        new("network", "Sieć", "", "PRZEGLĄD"),
        new("transfers", "Przesyłanie", "", "PLIKI I SCHOWEK"),
        new("clipboard", "Schowek", "", "PLIKI I SCHOWEK"),
        new("sync", "Ferry Sync", "", "PLIKI I SCHOWEK"),
        new("phone", "Telefon", "", "PLIKI I SCHOWEK"),
        new("settings", "Ustawienia", "", "APLIKACJA"),
    ];

    public AppWindow(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        WindowTheme.Apply(this);
        BuildNav();
        // Ekran powitalny zamiast sekcji przy pierwszym uruchomieniu (bez sparowanych komputerów).
        if (model.ShowsWelcome) ShowWelcome();
        else Select(model.Settings.MainSection);
        Closed += (_, _) => Page.Content = null;
    }

    private void BuildNav()
    {
        string? group = null;
        foreach (var section in Sections)
        {
            if (section.Group != group)
            {
                group = section.Group;
                Nav.Items.Add(new ListBoxItem
                {
                    IsEnabled = false, Focusable = false, Margin = new Thickness(10, Nav.Items.Count == 0 ? 0 : 14, 0, 4),
                    Template = HeaderTemplate,
                    Content = new TextBlock { Text = group, Style = (Style)FindResource("SectionLabel"), Foreground = (Brush)FindResource("TextFaint") },
                });
            }
            var row = new StackPanel { Orientation = Orientation.Horizontal };
            row.Children.Add(new TextBlock
            {
                Text = section.Glyph, FontFamily = (FontFamily)FindResource("Icons"), FontSize = 15, Width = 22,
                Foreground = (Brush)FindResource("AccentLight"), VerticalAlignment = VerticalAlignment.Center,
            });
            row.Children.Add(new TextBlock { Text = section.Title, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            Nav.Items.Add(new ListBoxItem { Style = (Style)FindResource("NavItem"), Content = row, Tag = section.Key });
        }
    }

    private static readonly ControlTemplate HeaderTemplate = CreateHeaderTemplate();

    private static ControlTemplate CreateHeaderTemplate()
    {
        var template = new ControlTemplate(typeof(ListBoxItem));
        template.VisualTree = new FrameworkElementFactory(typeof(ContentPresenter));
        return template;
    }

    /// <summary>Wybiera sekcję (np. z okienka nad zasobnikiem: „Historia” → Przesyłanie, „Telefon”, zębatka → Ustawienia).</summary>
    public void Select(string? key)
    {
        var target = Nav.Items.OfType<ListBoxItem>().FirstOrDefault(i => (string?)i.Tag == key)
            ?? Nav.Items.OfType<ListBoxItem>().First(i => i.Tag != null);
        if (Nav.SelectedItem == target) ShowSection((string)target.Tag);
        else Nav.SelectedItem = target;
    }

    private bool _welcome;

    public void ShowWelcome()
    {
        _welcome = true;
        Nav.SelectedItem = null;
        Page.Content = new WelcomePage(_model, done: () =>
        {
            _welcome = false;
            Select("devices");
        });
    }

    private void OnNavChanged(object sender, SelectionChangedEventArgs e)
    {
        if (Nav.SelectedItem is not ListBoxItem { Tag: string key }) return;
        // Wybór sekcji zamyka ekran powitalny.
        if (_welcome)
        {
            _welcome = false;
            _model.WelcomeDone = true;
        }
        ShowSection(key);
    }

    private void ShowSection(string key)
    {
        // Telefon nie jest przywracany przy starcie (serwer tylko na żądanie).
        if (key != "phone") _model.MainSection = key;
        try
        {
            Page.Content = key switch
            {
                "groups" => new GroupsPage(_model),
                "network" => new NetworkPage(_model),
                "transfers" => new TransfersPage(_model),
                "clipboard" => new ClipboardPage(_model),
                "sync" => new SyncPage(_model),
                "phone" => new PhonePage(_model),
                "settings" => new SettingsPage(_model),
                _ => new DevicesPage(_model),
            };
        }
        catch (Exception ex)
        {
            Page.Content = new TextBlock { Text = ex.Message, Margin = new Thickness(24), TextWrapping = TextWrapping.Wrap };
        }
    }

    private void OnOpenFolder(object sender, RoutedEventArgs e) => _model.OpenDownloads();

    /// <summary>Pokazuje okno (przywraca z paska zadań) na wierzchu.</summary>
    public void Bring()
    {
        if (!IsVisible) Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
    }
}
