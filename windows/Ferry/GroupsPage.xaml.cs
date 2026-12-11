using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Ferry.Core;
using Microsoft.Win32;

namespace Ferry;

/// <summary>Karta grupy: członkowie, nadawanie ekranu, sterowanie, wspólny folder.</summary>
public sealed class GroupCardVM(AppModel model, FerryGroup group) : Observable
{
    public FerryGroup Group { get; } = group;
    public string Name => Group.Name;
    public bool Locked => Group.Locked;
    public List<GroupMemberVM> Members { get; } = model.Members(group);
    public List<DeviceVM> Streamers { get; } = model.Streamers(group.Id);
    public string MembersText => Members.Count == 1 ? "1 w grupie" : $"{Members.Count} w grupie";

    private bool _pinVisible;
    public bool PinVisible { get => _pinVisible; set { if (Set(ref _pinVisible, value)) Raise(nameof(PinShown)); } }
    public string PinShown => _pinVisible ? Group.Pin : new string('•', Group.Pin.Length);

    public bool Streaming { get => model.IsStreaming(Group.Id); set => model.SetStreaming(Group, value); }
    public bool AllowControl { get => model.AllowsGroupControl(Group.Id); set => model.SetGroupControl(Group, value); }

    /// <summary>Ogólna zgoda z Ustawień i tak pozwala każdemu sparowanemu komputerowi oglądać/sterować — przełączniki grupy tylko dokładają.</summary>
    public bool GlobalAccess => model.AllowScreenView || model.AllowControl;
    public string GlobalAccessText => model.AllowControl
        ? "Ustawienia pozwalają każdemu sparowanemu komputerowi oglądać ten ekran i sterować nim — także bez tych przełączników."
        : "Ustawienia pozwalają każdemu sparowanemu komputerowi oglądać ten ekran — także bez tych przełączników.";
    public bool SyncEnabled { get => model.IsGroupSyncing(Group.Id); set { model.SetGroupSync(Group, value); Raise(nameof(SyncEnabled), nameof(SyncText)); } }

    public string SyncText => SyncEnabled
        ? $"Ferry Sync\\{model.SyncFolderName("group:" + Group.Id, Group.Name)} · {model.SyncState("group:" + Group.Id).Text}"
        : $"Ferry Sync\\{model.SyncFolderName("group:" + Group.Id, Group.Name)} — ten sam u każdego członka, który go włączy.";
}

/// <summary>Sekcja „Grupy” (PROTOCOL 9): moje grupy, grupy w sieci (dołącz PIN-em), nowa grupa.</summary>
public partial class GroupsPage : UserControl
{
    private readonly AppModel _model;
    private readonly DispatcherTimer _refresh = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly HashSet<string> _visiblePins = [];

    public GroupsPage(AppModel model)
    {
        _model = model;
        DataContext = model;
        InitializeComponent();
        NewPin.Text = GroupCrypto.RandomPin();
        Reload();
        model.GroupsChanged += Reload;
        // Grupy w sieci i członkowie zmieniają się z rozgłoszeniami.
        _refresh.Tick += (_, _) => Reload();
        _refresh.Start();
        Unloaded += (_, _) => { model.GroupsChanged -= Reload; _refresh.Stop(); };
    }

    private string _nearbyKey = "";

    private void Reload()
    {
        // Nie przebudowujemy, gdy użytkownik wpisuje PIN (stracilibyśmy pole).
        if (IsKeyboardFocusWithin && Keyboard.FocusedElement is PasswordBox) return;
        Cards.ItemsSource = _model.Groups.Select(g => new GroupCardVM(_model, g) { PinVisible = _visiblePins.Contains(g.Id) }).ToList();
        var nearby = _model.NearbyGroups();
        var key = string.Join("|", nearby.Select(n => n.Id + n.Hosts.Count));
        if (key != _nearbyKey)
        {
            _nearbyKey = key;
            Nearby.ItemsSource = nearby;
        }
        NoNearby.Visibility = nearby.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private static T? Of<T>(object sender) where T : class => (sender as FrameworkElement)?.DataContext as T;

    private void OnTogglePin(object sender, RoutedEventArgs e)
    {
        if (Of<GroupCardVM>(sender) is not { } card) return;
        card.PinVisible = !card.PinVisible;
        if (card.PinVisible) _visiblePins.Add(card.Group.Id); else _visiblePins.Remove(card.Group.Id);
    }

    private void OnCopyPin(object sender, RoutedEventArgs e)
    {
        if (Of<GroupCardVM>(sender) is { } card) Clipboard.SetText(card.Group.Pin);
    }

    /// <summary>Wyłącza ogólną zgodę na podgląd i sterowanie — zostaje tylko dostęp z grup (jeśli włączony).</summary>
    private void OnDisableGlobal(object sender, RoutedEventArgs e)
    {
        _model.AllowScreenView = false;
        _model.AllowControl = false;
        Reload();
    }

    private void OnUnlock(object sender, RoutedEventArgs e) { if (Of<GroupCardVM>(sender) is { } c) _model.UnlockGroup(c.Group); }
    private void OnOpenFolder(object sender, RoutedEventArgs e) { if (Of<GroupCardVM>(sender) is { } c) _model.OpenGroupSyncFolder(c.Group); }
    private void OnWatch(object sender, RoutedEventArgs e) { if (Of<DeviceVM>(sender) is { } d) _model.OpenScreen(d, control: false); }

    private void OnMemberView(object sender, RoutedEventArgs e)
    {
        if (Of<GroupMemberVM>(sender) is not { } member || _model.Devices.FirstOrDefault(d => d.Id == member.Id) is not { } device) return;
        _model.OpenScreen(device, control: (sender as FrameworkElement)?.Tag as string == "control");
    }

    private void OnSendToGroup(object sender, RoutedEventArgs e)
    {
        if (Of<GroupCardVM>(sender) is not { } card) return;
        var dialog = new OpenFileDialog { Multiselect = true, Title = $"Wyślij do grupy „{card.Name}”" };
        if (dialog.ShowDialog(Window.GetWindow(this)) == true) _model.SendFilesToGroup(dialog.FileNames, card.Group);
    }

    private void OnLeave(object sender, RoutedEventArgs e)
    {
        if (Of<GroupCardVM>(sender) is not { } card) return;
        var answer = MessageBox.Show(Window.GetWindow(this),
            "Komputery sparowane tylko przez tę grupę zostaną zapomniane (po obu stronach). Sparowane kodem zostają.",
            $"Wyjść z grupy „{card.Name}”?", MessageBoxButton.OKCancel, MessageBoxImage.Question);
        if (answer == MessageBoxResult.OK) _model.LeaveGroup(card.Group);
    }

    private async void OnJoin(object sender, RoutedEventArgs e)
    {
        if (Of<NearbyGroupVM>(sender) is not { } nearby || sender is not Button { Tag: PasswordBox pin } button) return;
        button.IsEnabled = false;
        JoinMessage.Visibility = Visibility.Collapsed;
        var error = await _model.JoinGroupAsync(nearby, pin.Password);
        button.IsEnabled = true;
        if (error != null)
        {
            JoinMessage.Text = $"„{nearby.Name}”: {error}";
            JoinMessage.Visibility = Visibility.Visible;
            return;
        }
        pin.Password = "";
        _nearbyKey = "";
        Reload();
    }

    private void OnCreate(object sender, RoutedEventArgs e)
    {
        var error = _model.CreateGroup(NewName.Text, NewPin.Text);
        CreateMessage.Text = error ?? "";
        CreateMessage.Visibility = error == null ? Visibility.Collapsed : Visibility.Visible;
        if (error != null) return;
        NewName.Text = "";
        NewPin.Text = GroupCrypto.RandomPin();
    }
}
