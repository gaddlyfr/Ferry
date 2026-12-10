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

Console.WriteLine(failures == 0 ? "WSZYSTKO OK" : $"BŁĘDY: {failures}");
return failures == 0 ? 0 : 1;
