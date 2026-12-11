using System.Collections.ObjectModel;
using System.IO;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using Ferry.Core;
using Microsoft.Win32;
using QRCoder;

namespace Ferry;

/// <summary>Plik na liście w oknie telefonu.</summary>
public sealed record PhoneItem(string Id, string Path, string Name, long Size)
{
    public string SizeText => TransferVM.FormatBytes(Size);
}

/// <summary>Telefon bez aplikacji: kod QR z adresem strony, pliki do pobrania i odebrane z telefonu.</summary>
public partial class PhonePage : UserControl
{
    private readonly AppModel _model;
    private readonly PhoneServer _server;
    private readonly ObservableCollection<PhoneItem> _shared = [], _received = [];

    public PhonePage(AppModel model)
    {
        _model = model;
        InitializeComponent();
        _server = new PhoneServer(model.Downloads, deviceName: model.DeviceName);
        _server.Received += (path, size) => Dispatcher.BeginInvoke(() =>
        {
            _received.Insert(0, new PhoneItem("", path, Path.GetFileName(path), size));
            UpdateEmpty();
            model.PhoneReceived(path, size);
        });
        SharedList.ItemsSource = _shared;
        ReceivedList.ItemsSource = _received;
        FillAddresses();
        // Serwer działa, póki strona jest otwarta; kod QR odświeża się przy zmianie sieci (nowy adres po zmianie Wi-Fi).
        Unloaded += (_, _) => { _server.Dispose(); NetworkChange.NetworkAddressChanged -= OnNetworkChanged; };
        NetworkChange.NetworkAddressChanged += OnNetworkChanged;
        UpdateEmpty();
    }

    private void OnNetworkChanged(object? sender, EventArgs e) => Dispatcher.BeginInvoke(FillAddresses);

    private void FillAddresses()
    {
        var current = AddressBox.SelectedItem as string;
        var fresh = Addresses();
        if (fresh.SequenceEqual(AddressBox.Items.Cast<string>())) return;
        AddressBox.Items.Clear();
        foreach (var address in fresh) AddressBox.Items.Add(address);
        AddressBox.Visibility = AddressBox.Items.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        AddressBox.SelectedIndex = current != null && fresh.Contains(current) ? fresh.IndexOf(current) : 0;
        if (AddressBox.Items.Count == 0)
        {
            UrlText.Text = "Brak połączenia z siecią — podłącz komputer do Wi-Fi albo kabla.";
            Qr.Source = null;
        }
    }

    /// <summary>Adresy IPv4 do kodu: najpierw karty z bramą (Wi-Fi, Ethernet), bez wirtualnych (Hyper-V, WSL, VPN) — na końcu Tailscale.</summary>
    public static List<string> Addresses()
    {
        var found = new List<(string Address, int Rank)>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var description = $"{nic.Name} {nic.Description}";
            bool virtualNic = new[] { "Hyper-V", "vEthernet", "VirtualBox", "VMware", "WSL", "Docker" }
                .Any(v => description.Contains(v, StringComparison.OrdinalIgnoreCase));
            bool tailscale = description.Contains("Tailscale", StringComparison.OrdinalIgnoreCase);
            if (virtualNic) continue;
            IPInterfaceProperties props;
            try { props = nic.GetIPProperties(); } catch (Exception) { continue; }
            bool gateway = props.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(System.Net.IPAddress.Any));
            foreach (var unicast in props.UnicastAddresses)
            {
                if (unicast.Address.AddressFamily != AddressFamily.InterNetwork || !PhoneServer.IsPrivate(unicast.Address)) continue;
                var text = unicast.Address.ToString();
                if (text.StartsWith("169.254.")) continue;
                found.Add((text, tailscale ? 2 : gateway ? 0 : 1));
            }
        }
        return found.OrderBy(f => f.Rank).Select(f => f.Address).Distinct().ToList();
    }

    private void OnAddressChanged(object sender, SelectionChangedEventArgs e)
    {
        if (AddressBox.SelectedItem is not string host) return;
        var url = _server.UrlFor(host);
        UrlText.Text = url;
        using var generator = new QRCodeGenerator();
        using var data = generator.CreateQrCode(url, QRCodeGenerator.ECCLevel.M);
        var png = new PngByteQRCode(data).GetGraphic(10, drawQuietZones: false);
        var image = new BitmapImage();
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.StreamSource = new MemoryStream(png);
        image.EndInit();
        Qr.Source = image;
    }

    private void OnCopy(object sender, RoutedEventArgs e)
    {
        if (UrlText.Text.StartsWith("http")) Clipboard.SetText(UrlText.Text);
    }

    // ------------------------------------------------------------------ pliki dla telefonu

    private void Share(IEnumerable<string> paths)
    {
        _server.Share(paths.Where(File.Exists));
        _shared.Clear();
        foreach (var f in _server.Shared) _shared.Add(new PhoneItem(f.Id, f.Path, f.Name, f.Size));
        UpdateEmpty();
    }

    private void OnAddFiles(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog { Multiselect = true, Title = "Pliki do pobrania na telefon" };
        if (dialog.ShowDialog(Window.GetWindow(this)) == true) Share(dialog.FileNames);
    }

    private void OnUnshare(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not PhoneItem item) return;
        _server.Unshare(item.Id);
        _shared.Remove(item);
        UpdateEmpty();
    }

    private void OnReveal(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is PhoneItem item && File.Exists(item.Path)) KnownFolders.Reveal(item.Path);
    }

    private void OnDragEnter(object sender, DragEventArgs e)
    {
        var ok = e.Data.GetDataPresent(DataFormats.FileDrop);
        e.Effects = ok ? DragDropEffects.Copy : DragDropEffects.None;
        if (ok) DropZone.BorderBrush = (System.Windows.Media.Brush)FindResource("Accent");
        e.Handled = true;
    }

    private void OnDragLeave(object sender, DragEventArgs e) => DropZone.ClearValue(Border.BorderBrushProperty);

    private void OnDrop(object sender, DragEventArgs e)
    {
        DropZone.ClearValue(Border.BorderBrushProperty);
        if (e.Data.GetData(DataFormats.FileDrop) is string[] files)
            Share(files.SelectMany(p => Directory.Exists(p) ? Directory.EnumerateFiles(p) : [p]));
    }

    private void UpdateEmpty()
    {
        ShareEmpty.Visibility = _shared.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        ReceivedEmpty.Visibility = _received.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }
}
