using Ferry;
using Ferry.Core;

// Ferry.H264Probe <screen-h264.bin z Maca> <plik wyjściowy ze strumieniem z kodera Windows>
int failures = 0;
void Check(bool ok, string what)
{
    Console.WriteLine($"{(ok ? "OK  " : "FAIL")} {what}");
    if (!ok) failures++;
}

// 1. Sonda — to samo, co aplikacja przy starcie.
Console.WriteLine($"Sonda: {WindowsH264.Status} -> Available={WindowsH264.Available}");
Console.WriteLine($"Sonda: {WindowsH264.Status}");
Check(WindowsH264.Available, "sonda H.264 (koder + dekoder)");

// 2. Koder Windows → dekoder Windows, 1280×720, ruchomy wzór; ile klatek opóźnienia.
const int w = 1280, h = 720, fps = 30, count = 60;
var stream = new List<(byte[] Data, bool IsKey)>();
try
{
    using var encoder = new MfH264Encoder();
    var bgr = new byte[w * 3 * h];
    var nv12 = new byte[w * h * 3 / 2];
    for (int n = 0; n < count; n++)
    {
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                int i = y * w * 3 + x * 3;
                bool box = x >= 100 + n * 10 && x < 300 + n * 10 && y >= 200 && y < 400;
                bgr[i] = (byte)(box ? 255 : x % 256);
                bgr[i + 1] = (byte)(box ? 255 : y % 256);
                bgr[i + 2] = (byte)(box ? 255 : 64);
            }
        ColorConvert.Bgr24ToNv12(bgr, w, h, w * 3, nv12);
        if (n == 30) encoder.RequestKeyframe();
        stream.AddRange(encoder.EncodeAll(nv12, w, h, fps, H264Rates.BitsPerSecond(w, h, 0.6, fps)));
    }
    Console.WriteLine($"Koder: {stream.Count}/{count} klatek, kluczowe: {string.Join(",", stream.Select((f, i) => (f, i)).Where(p => p.f.IsKey).Select(p => p.i))}, " +
                      $"śr. {stream.Sum(f => f.Data.Length) / Math.Max(stream.Count, 1)} B, NAL pierwszej: {string.Join(",", H264.NalTypes(stream.FirstOrDefault().Data ?? []).Take(8))}");
    Check(stream.Count >= count - 5, "koder oddaje (prawie) każdą klatkę od razu");
    Check(stream.Count > 0 && stream[0].IsKey && H264.HasParameterSets(stream[0].Data), "pierwsza klatka kluczowa z SPS/PPS");
}
catch (Exception e) { Check(false, $"koder: {e}"); }

int DecodeAll(IEnumerable<byte[]> frames, string name, int width, int height, out int firstAt)
{
    firstAt = -1;
    int decoded = 0, index = 0;
    try
    {
        using var decoder = new MfH264Decoder();
        foreach (var data in frames)
        {
            var image = decoder.Decode(data, width, height);
            if (image is { } img)
            {
                decoded++;
                if (firstAt < 0)
                {
                    firstAt = index;
                    Console.WriteLine($"{name}: pierwszy obraz po klatce {index}: {img.Width}×{img.Height}, piksel(0,0) BGRA={img.Bgra[0]},{img.Bgra[1]},{img.Bgra[2]},{img.Bgra[3]}");
                }
            }
            index++;
        }
        Console.WriteLine($"{name}: zdekodowano {decoded}/{index}, po opróżnieniu jeszcze {decoder.Flush()}");
    }
    catch (Exception e) { Console.WriteLine($"{name}: wyjątek {e}"); }
    return decoded;
}

int winDecoded = DecodeAll(stream.Select(f => f.Data), "Windows→Windows", w, h, out int winFirst);
Check(winDecoded >= stream.Count - 3 && winFirst is >= 0 and <= 1, "dekoder Windows: obraz od razu (≤1 klatka opóźnienia)");

// 3. Strumień nagrany koderem Maca (testvectors/screen-h264.bin) → dekoder Windows.
if (args.Length > 0 && File.Exists(args[0]))
{
    var mac = new List<byte[]>();
    var bytes = File.ReadAllBytes(args[0]);
    for (int p = 0; p < bytes.Length;)
    {
        int len = (bytes[p + 1] << 24) | (bytes[p + 2] << 16) | (bytes[p + 3] << 8) | bytes[p + 4];
        mac.Add(bytes[(p + 5)..(p + 5 + len)]);
        p += 5 + len;
    }
    int macDecoded = DecodeAll(mac, "Mac→Windows", 320, 180, out int macFirst);
    Check(macDecoded >= mac.Count - 3 && macFirst is >= 0 and <= 1, "dekoder Windows: strumień z Maca");
}

// 4. Zapis strumienia z kodera Windows (do sprawdzenia dekoderem Maca).
if (args.Length > 1)
{
    using var file = File.Create(args[1]);
    foreach (var (data, key) in stream)
    {
        file.WriteByte((byte)(key ? 1 : 0));
        file.Write([(byte)(data.Length >> 24), (byte)(data.Length >> 16), (byte)(data.Length >> 8), (byte)data.Length]);
        file.Write(data);
    }
}

// 5. Pomiar (bez oceny): gdzie idzie czas na klatkę po stronie nadawcy Windows.
Console.WriteLine($"Procesory: {Environment.ProcessorCount}");
foreach (var (bw, bh) in new[] { (1920, 1080), (1280, 720) })
{
    var bgr = new byte[bw * 3 * bh];
    var nv = new byte[bw * bh * 3 / 2];
    new Random(1).NextBytes(bgr);
    var sw = System.Diagnostics.Stopwatch.StartNew();
    for (int i = 0; i < 20; i++) ColorConvert.Bgr24ToNv12(bgr, bw, bh, bw * 3, nv);
    double convert = sw.Elapsed.TotalMilliseconds / 20;
    using var enc = new MfH264Encoder();
    var times = new List<double>();
    for (int n = 0; n < 40; n++)
    {
        // Ruch: przesuwany pas, reszta stała (jak typowy ekran).
        for (int y = 0; y < bh; y++) bgr[y * bw * 3 + (n * 30 % (bw * 3))] ^= 0xFF;
        ColorConvert.Bgr24ToNv12(bgr, bw, bh, bw * 3, nv);
        sw.Restart();
        enc.EncodeAll(nv, bw, bh, 60, H264Rates.BitsPerSecond(bw, bh, 0.6, 60));
        times.Add(sw.Elapsed.TotalMilliseconds);
    }
    var steady = times.Skip(5).OrderBy(t => t).ToList();
    sw.Restart();
    for (int i = 0; i < 20; i++) ColorConvert.Bgr24ToNv12(bgr.AsSpan(), bw, bh, bw * 3, nv.AsSpan());
    double convertSerial = sw.Elapsed.TotalMilliseconds / 20;
    Console.WriteLine($"POMIAR {bw}×{bh}: konwersja BGR→NV12 {convert:F1} ms (1 rdzeń {convertSerial:F1}), kodowanie mediana {steady[steady.Count / 2]:F1} ms, max {steady[^1]:F1} ms");
    // Strona odbiorcza: dekodowanie + NV12→BGRA.
    var encoded = new List<byte[]>();
    using (var enc2 = new MfH264Encoder())
        for (int n = 0; n < 40; n++)
        {
            for (int y = 0; y < bh; y++) bgr[y * bw * 3 + (n * 30 % (bw * 3))] ^= 0xFF;
            ColorConvert.Bgr24ToNv12(bgr, bw, bh, bw * 3, nv);
            encoded.AddRange(enc2.EncodeAll(nv, bw, bh, 60, H264Rates.BitsPerSecond(bw, bh, 0.6, 60)).Select(f => f.Data));
        }
    using var dec = new MfH264Decoder();
    var dtimes = new List<double>();
    foreach (var data in encoded)
    {
        sw.Restart();
        dec.Decode(data, bw, bh);
        dtimes.Add(sw.Elapsed.TotalMilliseconds);
    }
    var dsteady = dtimes.Skip(5).OrderBy(t => t).ToList();
    Console.WriteLine($"POMIAR {bw}×{bh}: dekodowanie + NV12→BGRA mediana {dsteady[dsteady.Count / 2]:F1} ms, max {dsteady[^1]:F1} ms");
}
Console.WriteLine("ICodecAPI koder: " + string.Join(", ", new (string, Guid, object)[]
{
    ("LowLatency", WindowsH264.LowLatency, true),
    ("RateControl", WindowsH264.RateControlMode, 0u),
    ("MeanBitRate", WindowsH264.MeanBitRate, 4_000_000u),
    ("QualityVsSpeed", WindowsH264.QualityVsSpeed, 0u),
}.Select(p =>
{
    var t = WindowsH264.Create(Vortice.MediaFoundation.TransformCategoryGuids.VideoEncoder, Vortice.MediaFoundation.VideoFormatGuids.NV12, Vortice.MediaFoundation.VideoFormatGuids.H264);
    var r = $"{p.Item1}={WindowsH264.TrySetCodecValue(t, p.Item2, p.Item3)}";
    t.Dispose();
    return r;
})));

// 6. Kopia ekranu: GDI (StretchBlt) i Desktop Duplication — tylko raport (maszyna CI może nie mieć pulpitu).
{
    int sw0 = Gdi.GetSystemMetrics(0), sh0 = Gdi.GetSystemMetrics(1);
    Console.WriteLine($"Ekran: {sw0}×{sh0}");
    try
    {
        var screen = Gdi.GetDC(IntPtr.Zero);
        var mem = Gdi.CreateCompatibleDC(screen);
        var bmp = Gdi.CreateCompatibleBitmap(screen, sw0, sh0);
        Gdi.SelectObject(mem, bmp);
        var sw = System.Diagnostics.Stopwatch.StartNew();
        for (int i = 0; i < 30; i++) Gdi.StretchBlt(mem, 0, 0, sw0, sh0, screen, 0, 0, sw0, sh0, 0x00CC0020);
        Console.WriteLine($"POMIAR kopia GDI: {sw.Elapsed.TotalMilliseconds / 30:F1} ms/klatkę");
        Gdi.DeleteObject(bmp); Gdi.DeleteDC(mem); Gdi.ReleaseDC(IntPtr.Zero, screen);
    }
    catch (Exception e) { Console.WriteLine($"GDI: {e.Message}"); }
    try
    {
        using var dda = new DesktopDuplication(0, 0);
        Console.WriteLine($"Desktop Duplication: {dda.SourceWidth}×{dda.SourceHeight}");
        var sw = System.Diagnostics.Stopwatch.StartNew();
        int fresh = 0;
        var first = dda.Grab(dda.SourceWidth & ~1, dda.SourceHeight & ~1, 500, out int st, out _);
        Console.WriteLine($"POMIAR pierwsza klatka DXGI: {sw.Elapsed.TotalMilliseconds:F1} ms, {first.Length} B");
        int tw = Math.Min(1280, dda.SourceWidth) & ~1, th = (int)Math.Round(dda.SourceHeight * (double)tw / dda.SourceWidth) & ~1;
        sw.Restart();
        for (int i = 0; i < 30; i++) { dda.Grab(tw, th, 8, out _, out bool same); if (!same) fresh++; }
        Console.WriteLine($"POMIAR DXGI {tw}×{th}: {sw.Elapsed.TotalMilliseconds / 30:F1} ms/wywołanie, nowych klatek {fresh}/30");
        // Mapowanie + zmniejszanie (zmiana rozmiaru wymusza nowy obraz z ostatniej kopii).
        sw.Restart();
        for (int i = 0; i < 30; i++) dda.Grab(i % 2 == 0 ? tw : tw - 2, th, 0, out _, out _);
        Console.WriteLine($"POMIAR DXGI mapowanie + zmniejszanie do ~{tw}×{th}: {sw.Elapsed.TotalMilliseconds / 30:F1} ms");
        sw.Restart();
        for (int i = 0; i < 30; i++) dda.Grab(i % 2 == 0 ? dda.SourceWidth & ~1 : (dda.SourceWidth & ~1) - 2, dda.SourceHeight & ~1, 0, out _, out _);
        Console.WriteLine($"POMIAR DXGI mapowanie + kopia w pełnym rozmiarze: {sw.Elapsed.TotalMilliseconds / 30:F1} ms");
    }
    catch (Exception e) { Console.WriteLine($"Desktop Duplication niedostępne: {e.GetType().Name}: {e.Message}"); }
}

Console.WriteLine(failures == 0 ? "WSZYSTKO OK" : $"BŁĘDY: {failures}");
return failures == 0 ? 0 : 1;

static class Gdi
{
    [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
    [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hwnd);
    [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleBitmap(IntPtr hdc, int w, int h);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hdc, IntPtr obj);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hdc);
    [System.Runtime.InteropServices.DllImport("gdi32.dll")] public static extern bool StretchBlt(IntPtr dest, int x, int y, int w, int h, IntPtr src, int sx, int sy, int sw, int sh, int rop);
}
