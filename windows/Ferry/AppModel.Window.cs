namespace Ferry;

/// <summary>Ustawienia głównego okna (jak na Macu): sekcja, ekran powitalny, otwieranie po uruchomieniu.</summary>
public sealed partial class AppModel
{
    public string MainSection
    {
        get => Settings.MainSection;
        set { if (Settings.MainSection == value) return; Settings.MainSection = value; Settings.Save(); }
    }

    /// <summary>Ekran powitalny: dopóki nie zamknięty, a domyślnie tylko bez sparowanych komputerów.</summary>
    public bool ShowsWelcome => Settings.WelcomeDone == false || Settings.WelcomeDone == null && Store.All.Count == 0;

    public bool WelcomeDone
    {
        get => !ShowsWelcome;
        set { Settings.WelcomeDone = value; Settings.Save(); Raise(nameof(WelcomeDone)); }
    }

    public bool OpenWindowOnLaunch
    {
        get => Settings.OpenWindowOnLaunch;
        set { Settings.OpenWindowOnLaunch = value; Settings.Save(); Raise(nameof(OpenWindowOnLaunch)); }
    }
}
