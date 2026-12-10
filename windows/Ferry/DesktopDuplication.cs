using Ferry.Core;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace Ferry;

/// <summary>Kopia ekranu przez Desktop Duplication (DXGI): obraz pulpitu prosto z karty graficznej, nowa klatka tylko,
/// gdy coś się zmieniło. Szybsze od GDI (StretchBlt czeka na odświeżenie pulpitu, ok. 30 kl./s). Bez kursora — dorysowuje go
/// wywołujący. Każdy błąd = wyjątek; wywołujący przechodzi wtedy na GDI.</summary>
public sealed class DesktopDuplication : IDisposable
{
    private readonly ID3D11Device _device;
    private readonly ID3D11DeviceContext _context;
    private readonly IDXGIOutput1 _output;
    private IDXGIOutputDuplication _duplication;
    private ID3D11Texture2D? _staging;
    private byte[]? _cached;
    private (int W, int H) _cachedSize;

    /// <summary>Lewy górny róg i rozmiar ekranu (piksele fizyczne).</summary>
    public int Left { get; }
    public int Top { get; }
    public int SourceWidth { get; }
    public int SourceHeight { get; }

    /// <summary>Duplikacja ekranu, którego lewy górny róg to (<paramref name="left"/>, <paramref name="top"/>) — ekran główny.</summary>
    public DesktopDuplication(int left, int top)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        for (uint a = 0; factory.EnumAdapters1(a, out var adapter).Success; a++)
        {
            using (adapter)
            {
                for (uint o = 0; adapter.EnumOutputs(o, out var output).Success; o++)
                {
                    var desc = output.Description;
                    if (!desc.AttachedToDesktop || desc.DesktopCoordinates.Left != left || desc.DesktopCoordinates.Top != top)
                    {
                        output.Dispose();
                        continue;
                    }
                    if (desc.Rotation is not (ModeRotation.Identity or ModeRotation.Unspecified))
                    {
                        output.Dispose();
                        throw new NotSupportedException("obrócony ekran");
                    }
                    // Urządzenie na tej karcie, do której podłączony jest ekran (laptopy z dwiema kartami).
                    D3D11.D3D11CreateDevice(adapter, DriverType.Unknown, DeviceCreationFlags.BgraSupport,
                        [FeatureLevel.Level_11_0, FeatureLevel.Level_10_1, FeatureLevel.Level_10_0], out ID3D11Device? device, out ID3D11DeviceContext? context).CheckError();
                    _device = device!;
                    _context = context!;
                    _output = output.QueryInterface<IDXGIOutput1>();
                    output.Dispose();
                    _duplication = _output.DuplicateOutput(_device);
                    Left = left;
                    Top = top;
                    SourceWidth = desc.DesktopCoordinates.Right - desc.DesktopCoordinates.Left;
                    SourceHeight = desc.DesktopCoordinates.Bottom - desc.DesktopCoordinates.Top;
                    return;
                }
            }
        }
        throw new NotSupportedException("nie znaleziono ekranu głównego w DXGI");
    }

    /// <summary>Obraz w rozmiarze docelowym (BGR24, wiersze co stride). same = nic się nie zmieniło od poprzedniego wywołania
    /// (zwracana poprzednia tablica). Czeka na nową klatkę najwyżej <paramref name="timeoutMs"/>.</summary>
    public byte[] Grab(int width, int height, int timeoutMs, out int stride, out bool same)
    {
        stride = (width * 3 + 3) & ~3;
        bool needImage = _cached == null || _cachedSize != (width, height);
        var result = _duplication.AcquireNextFrame((uint)timeoutMs, out var info, out var resource);
        if (result == Vortice.DXGI.ResultCode.WaitTimeout)
        {
            if (!needImage)
            {
                same = true;
                return _cached!;
            }
            // Pierwsza klatka albo zmiana rozmiaru przy nieruchomym ekranie: z ostatniej kopii albo czekamy dłużej.
            if (_staging == null)
            {
                result = _duplication.AcquireNextFrame(500, out info, out resource);
                if (result == Vortice.DXGI.ResultCode.WaitTimeout) throw new TimeoutException("brak pierwszej klatki");
            }
        }
        if (result == Vortice.DXGI.ResultCode.AccessLost)
        {
            // Zmiana trybu ekranu, ekran blokady, UAC… — nowa duplikacja (jeśli się nie da: wyjątek → GDI).
            _duplication.Dispose();
            _duplication = _output.DuplicateOutput(_device);
            _cached = null;
            throw new InvalidOperationException("utracony dostęp do pulpitu");
        }
        if (resource != null)
        {
            try
            {
                result.CheckError();
                // LastPresentTime == 0 — zmienił się tylko kursor; obraz w kopii jest aktualny.
                if (info.LastPresentTime != 0 || _staging == null)
                {
                    using var texture = resource.QueryInterface<ID3D11Texture2D>();
                    var desc = texture.Description;
                    if (_staging == null || _staging.Description.Width != desc.Width || _staging.Description.Height != desc.Height)
                    {
                        _staging?.Dispose();
                        _staging = _device.CreateTexture2D(new Texture2DDescription
                        {
                            Width = desc.Width, Height = desc.Height, MipLevels = 1, ArraySize = 1, Format = desc.Format,
                            SampleDescription = new SampleDescription(1, 0), Usage = ResourceUsage.Staging,
                            CPUAccessFlags = CpuAccessFlags.Read,
                        });
                    }
                    _context.CopyResource(_staging, texture);
                }
            }
            finally
            {
                resource.Dispose();
                _duplication.ReleaseFrame();
            }
        }
        var mapped = _context.Map(_staging!, 0, MapMode.Read);
        var pixels = new byte[stride * height]; // nowa tablica — poprzednią może jeszcze czytać koder
        try
        {
            var sd = _staging!.Description;
            ColorConvert.ScaleBgraToBgr24(mapped.DataPointer, (int)sd.Width, (int)sd.Height, (int)mapped.RowPitch, pixels, width, height, stride);
        }
        finally
        {
            _context.Unmap(_staging!, 0);
        }
        _cached = pixels;
        _cachedSize = (width, height);
        same = false;
        return pixels;
    }

    /// <summary>Poprzedni obraz został zmieniony przez wywołującego (np. dorysowany kursor) — zapamiętaj nową wersję.</summary>
    public void Remember(byte[] pixels) => _cached = pixels;

    public void Dispose()
    {
        _staging?.Dispose();
        _duplication?.Dispose();
        _output?.Dispose();
        _context?.Dispose();
        _device?.Dispose();
    }
}
