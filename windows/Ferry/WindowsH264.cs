using System.IO;
using System.Runtime.InteropServices;
using Ferry.Core;
using Vortice.MediaFoundation;

namespace Ferry;

/// <summary>Ustawienia koderów Media Foundation (ICodecAPI) — Vortice go nie udostępnia, więc deklarujemy sami.</summary>
[ComImport, Guid("901db4c7-31ce-41a2-85dc-8fa0bf41b8da"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
internal interface ICodecApi
{
    [PreserveSig] int IsSupported(ref Guid api);
    [PreserveSig] int IsModifiable(ref Guid api);
    [PreserveSig] int GetParameterRange(ref Guid api, IntPtr min, IntPtr max, IntPtr step);
    [PreserveSig] int GetParameterValues(ref Guid api, IntPtr values, IntPtr count);
    [PreserveSig] int GetDefaultValue(ref Guid api, IntPtr value);
    [PreserveSig] int GetValue(ref Guid api, IntPtr value);
    [PreserveSig] int SetValue(ref Guid api, [In, MarshalAs(UnmanagedType.Struct)] ref object value);
}

/// <summary>H.264 przez Media Foundation (koder i dekoder Microsoftu, synchroniczne). Sonda przy starcie: gdy się nie da —
/// Ferry na Windows zostaje przy JPEG (nie zgłasza „h264”).</summary>
public static class WindowsH264
{
    private const uint SyncMft = 0x1, SortAndFilter = 0x40;
    internal static readonly Guid LowLatency = new("9c27891a-ed7a-40e1-88e8-b22727a024ee");
    internal static readonly Guid RateControlMode = new("1c0608e9-370c-4710-8a58-cb6181c42423");
    internal static readonly Guid MeanBitRate = new("f7222374-2144-4815-b550-a37f8e12ee52");
    internal static readonly Guid ForceKeyFrame = new("398c1b98-8353-475a-9ef2-8f265d260345");
    internal static readonly Guid QualityVsSpeed = new("98332df8-03cd-476b-89fa-3f9e442dec9f");

    private static bool? _available;
    private static readonly object Lock = new();

    /// <summary>Wynik sondy do pokazania w ustawieniach („dostępne” albo powód).</summary>
    public static string Status { get; private set; } = "nie sprawdzono";

    /// <summary>Czy na tym komputerze da się kodować i dekodować H.264 (raz sprawdzane: kilka klatek przez koder i dekoder).</summary>
    public static bool Available
    {
        get
        {
            lock (Lock)
            {
                if (_available is { } known) return known;
                try
                {
                    Startup();
                    const int w = 320, h = 240;
                    var frames = new List<byte[]>();
                    using (var encoder = new MfH264Encoder())
                    {
                        // Koder bywa o kilka klatek „do tyłu” — podajemy ruchomy wzór, aż coś wyjdzie.
                        for (int n = 0; n < 30 && frames.Count < 5; n++)
                        {
                            var nv12 = new byte[w * h * 3 / 2];
                            for (int i = 0; i < w * h; i++) nv12[i] = (byte)(16 + (i + n * 7) % 200);
                            Array.Fill(nv12, (byte)128, w * h, w * h / 2);
                            foreach (var frame in encoder.EncodeAll(nv12, w, h, 30, 1_000_000)) frames.Add(frame.Data);
                        }
                    }
                    if (frames.Count == 0) throw new InvalidOperationException("koder nie oddał żadnej klatki");
                    using var decoder = new MfH264Decoder();
                    int decoded = frames.Count(f => decoder.Decode(f) != null);
                    if (decoded == 0)
                    {
                        // Dekoder trzyma klatki mimo trybu niskiego opóźnienia — wtedy podgląd byłby opóźniony, więc to porażka.
                        int held = decoder.Flush();
                        throw new InvalidOperationException(held > 0
                            ? $"dekoder oddaje obraz dopiero po opróżnieniu ({held} klatek)"
                            : $"dekoder nie oddał obrazu ({frames.Count} klatek z kodera, typy NAL: {string.Join(",", H264.NalTypes(frames[0]).Take(6))})");
                    }
                    _available = true;
                    Status = "dostępne";
                }
                catch (Exception e)
                {
                    _available = false;
                    Status = $"niedostępne — {e.Message}";
                }
                Log($"H.264: {Status}");
                return _available.Value;
            }
        }
    }

    /// <summary>Folder dziennika (aplikacja ustawia %APPDATA%\Ferry; null — bez dziennika).</summary>
    public static string? LogFolder { get; set; }

    /// <summary>Dziennik w %APPDATA%\Ferry\ferry.log (do diagnozy na PC).</summary>
    public static void Log(string line)
    {
        if (LogFolder == null) return;
        // Wołane z wielu wątków (haki, sieć, UI) — zapis po kolei.
        lock (LogLock)
        {
            try { File.AppendAllText(Path.Combine(LogFolder, "ferry.log"), $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {line}{Environment.NewLine}"); }
            catch (Exception) { /* trudno */ }
        }
    }

    private static readonly object LogLock = new();

    private static bool _started;

    internal static void Startup()
    {
        if (_started) return;
        MediaFactory.MFStartup(false).CheckError();
        _started = true;
    }

    internal static IMFTransform Create(Guid category, Guid input, Guid output)
    {
        Startup();
        using var list = MediaFactory.MFTEnumEx(category, SyncMft | SortAndFilter,
            new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = input },
            new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = output });
        foreach (var activate in list)
        {
            IMFTransform transform;
            try { transform = activate.ActivateObject<IMFTransform>(); } catch (Exception) { continue; }
            // MF_LOW_LATENCY: bez tego dekoder Microsoftu trzyma do 16 klatek, zanim cokolwiek odda.
            try { transform.Attributes.Set(LowLatency, 1u); } catch (Exception) { /* nie każdy MFT ma atrybuty */ }
            return transform;
        }
        throw new InvalidOperationException("Brak kodeka H.264");
    }

    /// <summary>ICodecAPI.SetValue; false = koder nie przyjął (wtedy zachowanie zastępcze).</summary>
    internal static bool SetCodecValue(IMFTransform transform, Guid api, object value) => TrySetCodecValue(transform, api, value) == "OK";

    /// <summary>Jak SetCodecValue, ale z opisem wyniku (do diagnozy).</summary>
    internal static string TrySetCodecValue(IMFTransform transform, Guid api, object value)
    {
        try
        {
            var codec = (ICodecApi)Marshal.GetObjectForIUnknown(transform.NativePointer);
            int hr = codec.SetValue(ref api, ref value);
            return hr >= 0 ? "OK" : $"HRESULT 0x{hr:X8}";
        }
        catch (Exception e)
        {
            return $"{e.GetType().Name}: {e.Message}";
        }
    }

    internal static byte[] Read(IMFSample sample)
    {
        using var buffer = sample.ConvertToContiguousBuffer();
        buffer.Lock(out var pointer, out _, out var length);
        try
        {
            var data = new byte[length];
            Marshal.Copy(pointer, data, 0, length);
            return data;
        }
        finally
        {
            buffer.Unlock();
        }
    }

    internal static IMFSample MakeSample(ReadOnlySpan<byte> data, long time, long duration)
    {
        var buffer = MediaFactory.MFCreateMemoryBuffer(data.Length);
        buffer.Lock(out var pointer, out _, out _);
        unsafe { data.CopyTo(new Span<byte>((void*)pointer, data.Length)); }
        buffer.Unlock();
        buffer.CurrentLength = data.Length;
        var sample = MediaFactory.MFCreateSample();
        sample.AddBuffer(buffer);
        buffer.Dispose();
        sample.SampleTime = time;
        sample.SampleDuration = duration;
        return sample;
    }

    /// <summary>Wynik ProcessOutput: klatka albo null (MFT potrzebuje więcej danych / zmiana formatu).</summary>
    internal static IMFSample? Pull(IMFTransform transform, out bool streamChange)
    {
        streamChange = false;
        var info = transform.GetOutputStreamInfo(0);
        bool provides = (info.Flags & (int)(OutputStreamInfoFlags.OutputStreamProvidesSamples | OutputStreamInfoFlags.OutputStreamCanProvideSamples)) != 0;
        IMFSample? own = null;
        if (!provides)
        {
            own = MediaFactory.MFCreateSample();
            using var buffer = MediaFactory.MFCreateMemoryBuffer(Math.Max(info.Size, 1 << 20));
            own.AddBuffer(buffer);
        }
        var output = new OutputDataBuffer { StreamID = 0, Sample = own! };
        var result = transform.ProcessOutput(ProcessOutputFlags.None, 1, ref output, out _);
        if (result == ResultCode.TransformNeedMoreInput) { own?.Dispose(); return null; }
        if (result == ResultCode.TransformStreamChange) { own?.Dispose(); streamChange = true; return null; }
        result.CheckError();
        output.Events?.Dispose();
        return output.Sample;
    }
}

/// <summary>Koder H.264 (Media Foundation): NV12 → Annex B; niskie opóźnienie, klatka kluczowa co 2 s albo na żądanie.</summary>
public sealed class MfH264Encoder : IDisposable
{
    private IMFTransform? _transform;
    private (int W, int H, int Fps) _config;
    private int _bitrate;
    private long _index;
    private bool _forceKey = true;
    private byte[]? _sequenceHeader;

    public void RequestKeyframe() => _forceKey = true;

    /// <summary>Kodowanie jednej klatki; null — koder jeszcze zbiera dane. Gdy odda kilka naraz — sklejone (kolejność zachowana).</summary>
    public (byte[] Data, bool IsKey)? Encode(byte[] nv12, int width, int height, int fps, int bitrate)
    {
        var all = EncodeAll(nv12, width, height, fps, bitrate);
        if (all.Count == 0) return null;
        if (all.Count == 1) return all[0];
        return ([.. all.SelectMany(f => f.Data)], all.Any(f => f.IsKey));
    }

    /// <summary>Podaje klatkę i odbiera wszystko, co koder ma gotowe.</summary>
    public List<(byte[] Data, bool IsKey)> EncodeAll(byte[] nv12, int width, int height, int fps, int bitrate)
    {
        if (_transform == null || _config != (width, height, fps)) Create(width, height, fps, bitrate);
        var transform = _transform!;
        if (bitrate != _bitrate && WindowsH264.SetCodecValue(transform, WindowsH264.MeanBitRate, (uint)bitrate)) _bitrate = bitrate;
        if (_forceKey)
        {
            // Bez ICodecAPI — nowy koder (zawsze zaczyna od klatki kluczowej).
            if (_index > 0 && !WindowsH264.SetCodecValue(transform, WindowsH264.ForceKeyFrame, 1u)) { Create(width, height, fps, bitrate); transform = _transform!; }
            _forceKey = false;
        }
        long duration = 10_000_000L / fps;
        var results = new List<(byte[], bool)>();
        using (var sample = WindowsH264.MakeSample(nv12, _index * duration, duration))
        {
            try
            {
                transform.ProcessInput(0, sample, 0);
            }
            catch (SharpGen.Runtime.SharpGenException e) when (e.ResultCode == ResultCode.Notaccepting)
            {
                // Koder ma jeszcze gotowe klatki — najpierw je odbieramy, potem podajemy nową.
                Collect(transform, results);
                transform.ProcessInput(0, sample, 0);
            }
        }
        _index++;
        Collect(transform, results);
        return results;
    }

    private void Collect(IMFTransform transform, List<(byte[], bool)> results)
    {
        for (int i = 0; i < 8; i++)
        {
            using var output = WindowsH264.Pull(transform, out var streamChange);
            if (streamChange) continue;
            if (output == null) return;
            var data = WindowsH264.Read(output);
            bool isKey = MediaFactory.MFGetAttributeUInt32(output, SampleAttributeKeys.CleanPoint, 0) != 0;
            // SPS i PPS przed klatką kluczową (część koderów trzyma je tylko w typie wyjścia).
            if (isKey && _sequenceHeader != null && !H264.HasParameterSets(data)) data = [.. _sequenceHeader, .. data];
            results.Add((data, isKey));
        }
    }

    private void Create(int width, int height, int fps, int bitrate)
    {
        _transform?.Dispose();
        var transform = WindowsH264.Create(TransformCategoryGuids.VideoEncoder, VideoFormatGuids.NV12, VideoFormatGuids.H264);
        using (var output = MediaFactory.MFCreateMediaType())
        {
            output.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            output.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.H264);
            output.Set(MediaTypeAttributeKeys.AvgBitrate, (uint)bitrate);
            MediaFactory.MFSetAttributeSize(output, MediaTypeAttributeKeys.FrameSize, (uint)width, (uint)height);
            MediaFactory.MFSetAttributeRatio(output, MediaTypeAttributeKeys.FrameRate, (uint)fps, 1);
            MediaFactory.MFSetAttributeRatio(output, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1);
            output.Set(MediaTypeAttributeKeys.InterlaceMode, 2u); // progresywny
            output.Set(MediaTypeAttributeKeys.Mpeg2Profile, 77u); // Main
            output.Set(MediaTypeAttributeKeys.MaxKeyframeSpacing, (uint)(fps * 2));
            transform.SetOutputType(0, output, 0);
        }
        using (var input = MediaFactory.MFCreateMediaType())
        {
            input.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            input.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.NV12);
            MediaFactory.MFSetAttributeSize(input, MediaTypeAttributeKeys.FrameSize, (uint)width, (uint)height);
            MediaFactory.MFSetAttributeRatio(input, MediaTypeAttributeKeys.FrameRate, (uint)fps, 1);
            MediaFactory.MFSetAttributeRatio(input, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1);
            input.Set(MediaTypeAttributeKeys.InterlaceMode, 2u);
            transform.SetInputType(0, input, 0);
        }
        WindowsH264.SetCodecValue(transform, WindowsH264.LowLatency, true);
        WindowsH264.SetCodecValue(transform, WindowsH264.RateControlMode, 0u); // CBR
        WindowsH264.SetCodecValue(transform, WindowsH264.MeanBitRate, (uint)bitrate);
        try
        {
            using var current = transform.GetOutputCurrentType(0);
            var header = current.GetBlob(MediaTypeAttributeKeys.MpegSequenceHeader);
            _sequenceHeader = header is { Length: > 0 } ? header : null;
        }
        catch (Exception) { _sequenceHeader = null; }
        transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, UIntPtr.Zero);
        transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, UIntPtr.Zero);
        _transform = transform;
        _config = (width, height, fps);
        _bitrate = bitrate;
        _index = 0;
    }

    public void Dispose()
    {
        _transform?.Dispose();
        _transform = null;
    }
}

/// <summary>Dekoder H.264 (Media Foundation): Annex B → BGRA32.</summary>
public sealed class MfH264Decoder : IDisposable
{
    private readonly IMFTransform _transform;
    private int _width, _height, _stride, _alignedHeight;
    private long _index;

    public MfH264Decoder()
    {
        _transform = WindowsH264.Create(TransformCategoryGuids.VideoDecoder, VideoFormatGuids.H264, VideoFormatGuids.NV12);
        using (var input = MediaFactory.MFCreateMediaType())
        {
            input.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            input.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.H264);
            _transform.SetInputType(0, input, 0);
        }
        WindowsH264.SetCodecValue(_transform, WindowsH264.LowLatency, true);
        SelectOutput();
        _transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, UIntPtr.Zero);
        _transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, UIntPtr.Zero);
    }

    /// <summary>Wybór NV12 na wyjściu i odczyt wymiarów (dekoder wyrównuje wysokość, np. 1080 → 1088).</summary>
    private void SelectOutput()
    {
        for (int i = 0; ; i++)
        {
            IMFMediaType type;
            try { type = _transform.GetOutputAvailableType(0, i); } catch (Exception) { break; }
            using (type)
            {
                if (type.GetGUID(MediaTypeAttributeKeys.Subtype) != VideoFormatGuids.NV12) continue;
                _transform.SetOutputType(0, type, 0);
                MediaFactory.MFGetAttributeSize(type, MediaTypeAttributeKeys.FrameSize, out var w, out var h);
                _width = (int)w;
                _alignedHeight = (int)h;
                _height = (int)h;
                _stride = (int)MediaFactory.MFGetAttributeUInt32(type, MediaTypeAttributeKeys.DefaultStride, w);
                if (_stride <= 0) _stride = (int)w;
                return;
            }
        }
    }

    /// <summary>Klatka BGRA32 (szerokość, wysokość, dane) albo null (dekoder potrzebuje więcej danych / błąd).</summary>
    public (int Width, int Height, byte[] Bgra)? Decode(byte[] annexB, int displayWidth = 0, int displayHeight = 0)
    {
        (int, int, byte[])? last = null;
        using (var sample = WindowsH264.MakeSample(annexB, _index * 333_333, 333_333))
        {
            try
            {
                _transform.ProcessInput(0, sample, 0);
            }
            catch (SharpGen.Runtime.SharpGenException e) when (e.ResultCode == ResultCode.Notaccepting)
            {
                last = Drain() ?? last;
                _transform.ProcessInput(0, sample, 0);
            }
        }
        _index++;
        for (int attempt = 0; attempt < 8; attempt++)
        {
            using var output = WindowsH264.Pull(_transform, out var streamChange);
            if (streamChange) { SelectOutput(); continue; }
            if (output == null) break;
            var nv12 = WindowsH264.Read(output);
            int width = displayWidth > 0 ? Math.Min(displayWidth, _width) : _width;
            int height = displayHeight > 0 ? Math.Min(displayHeight, _height) : _height;
            int uvOffset = _stride * _alignedHeight;
            if (nv12.Length < uvOffset + _stride * height / 2) break;
            var bgra = new byte[width * height * 4];
            ColorConvert.Nv12ToBgra32(nv12, width, height, _stride, uvOffset, bgra);
            last = (width, height, bgra);
        }
        return last;
    }

    /// <summary>Opróżnienie dekodera (koniec strumienia); liczba oddanych klatek — tylko do diagnozy.</summary>
    public int Flush()
    {
        try
        {
            _transform.ProcessMessage(TMessageType.MessageCommandDrain, UIntPtr.Zero);
            int count = 0;
            for (int i = 0; i < 32; i++)
            {
                if (Drain() is { }) count++;
                else if (i > 2) break;
            }
            return count;
        }
        catch (Exception)
        {
            return 0;
        }
    }

    /// <summary>Odbiór klatki, która utknęła w dekoderze (bez nowych danych).</summary>
    public (int Width, int Height, byte[] Bgra)? Drain()
    {
        try
        {
            using var output = WindowsH264.Pull(_transform, out var streamChange);
            if (streamChange) { SelectOutput(); return null; }
            if (output == null) return null;
            var nv12 = WindowsH264.Read(output);
            int uvOffset = _stride * _alignedHeight;
            if (nv12.Length < uvOffset + _stride * _height / 2) return null;
            var bgra = new byte[_width * _height * 4];
            ColorConvert.Nv12ToBgra32(nv12, _width, _height, _stride, uvOffset, bgra);
            return (_width, _height, bgra);
        }
        catch (Exception)
        {
            return null;
        }
    }

    public void Dispose() => _transform.Dispose();
}
