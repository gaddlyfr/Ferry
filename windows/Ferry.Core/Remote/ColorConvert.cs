namespace Ferry.Core;

/// <summary>Konwersje kolorów dla H.264 (BT.601, zakres ograniczony): BGR24 → NV12 (koder) i NV12 → BGRA32 (dekoder).</summary>
public static class ColorConvert
{
    /// <summary>Wierszy na jedno zadanie przy podziale na rdzenie (parzyste — NV12 łączy wiersze parami).</summary>
    private const int Band = 64;

    /// <summary>BGR24 → NV12 na kilku rdzeniach (pasy wierszy).</summary>
    public static void Bgr24ToNv12(byte[] bgr, int width, int height, int stride, byte[] nv12)
    {
        if (width * height < 640 * 480) { Bgr24ToNv12(bgr.AsSpan(), width, height, stride, nv12.AsSpan()); return; }
        Parallel.For(0, (height + Band - 1) / Band, band =>
            Bgr24ToNv12Rows(bgr, width, height, stride, nv12, band * Band, Math.Min(height, (band + 1) * Band)));
    }

    /// <summary>BGR24 (wiersze co <paramref name="stride"/> bajtów) → NV12 (Y: width×height, potem UV przeplatane: width×height/2).</summary>
    public static void Bgr24ToNv12(ReadOnlySpan<byte> bgr, int width, int height, int stride, Span<byte> nv12) =>
        Bgr24ToNv12Rows(bgr, width, height, stride, nv12, 0, height);

    private static void Bgr24ToNv12Rows(ReadOnlySpan<byte> bgr, int width, int height, int stride, Span<byte> nv12, int from, int to)
    {
        var y = nv12[..(width * height)];
        var uv = nv12.Slice(width * height, width * height / 2);
        for (int row = from; row < to; row += 2)
        {
            var line0 = bgr.Slice(row * stride, width * 3);
            var line1 = bgr.Slice((row + 1) * stride, width * 3);
            var y0 = y.Slice(row * width, width);
            var y1 = y.Slice((row + 1) * width, width);
            var uvRow = uv.Slice(row / 2 * width, width);
            for (int x = 0; x < width; x += 2)
            {
                int i = x * 3;
                int b00 = line0[i], g00 = line0[i + 1], r00 = line0[i + 2];
                int b01 = line0[i + 3], g01 = line0[i + 4], r01 = line0[i + 5];
                int b10 = line1[i], g10 = line1[i + 1], r10 = line1[i + 2];
                int b11 = line1[i + 3], g11 = line1[i + 4], r11 = line1[i + 5];
                y0[x] = Luma(r00, g00, b00);
                y0[x + 1] = Luma(r01, g01, b01);
                y1[x] = Luma(r10, g10, b10);
                y1[x + 1] = Luma(r11, g11, b11);
                int r = (r00 + r01 + r10 + r11 + 2) >> 2, g = (g00 + g01 + g10 + g11 + 2) >> 2, b = (b00 + b01 + b10 + b11 + 2) >> 2;
                uvRow[x] = (byte)(((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128);
                uvRow[x + 1] = (byte)(((112 * r - 94 * g - 18 * b + 128) >> 8) + 128);
            }
        }
    }

    private static byte Luma(int r, int g, int b) => (byte)(((66 * r + 129 * g + 25 * b + 128) >> 8) + 16);

    /// <summary>NV12 → BGRA32 na kilku rdzeniach (pasy wierszy).</summary>
    public static void Nv12ToBgra32(byte[] nv12, int width, int height, int nvStride, int uvOffset, byte[] bgra)
    {
        if (width * height < 640 * 480) { Nv12ToBgra32(nv12.AsSpan(), width, height, nvStride, uvOffset, bgra.AsSpan()); return; }
        Parallel.For(0, (height + Band - 1) / Band, band =>
            Nv12ToBgra32Rows(nv12, width, nvStride, uvOffset, bgra, band * Band, Math.Min(height, (band + 1) * Band)));
    }

    /// <summary>NV12 (wiersze co <paramref name="nvStride"/>, płaszczyzna UV od <paramref name="uvOffset"/>) → BGRA32 (wiersze co width×4).</summary>
    public static void Nv12ToBgra32(ReadOnlySpan<byte> nv12, int width, int height, int nvStride, int uvOffset, Span<byte> bgra) =>
        Nv12ToBgra32Rows(nv12, width, nvStride, uvOffset, bgra, 0, height);

    private static void Nv12ToBgra32Rows(ReadOnlySpan<byte> nv12, int width, int nvStride, int uvOffset, Span<byte> bgra, int from, int to)
    {
        for (int row = from; row < to; row++)
        {
            var yRow = nv12.Slice(row * nvStride, width);
            var uvRow = nv12.Slice(uvOffset + row / 2 * nvStride, width);
            var output = bgra.Slice(row * width * 4, width * 4);
            for (int x = 0; x < width; x++)
            {
                int c = 298 * (yRow[x] - 16), d = uvRow[x & ~1] - 128, e = uvRow[(x & ~1) + 1] - 128;
                int o = x * 4;
                output[o] = Clip((c + 516 * d + 128) >> 8);
                output[o + 1] = Clip((c - 100 * d - 208 * e + 128) >> 8);
                output[o + 2] = Clip((c + 409 * e + 128) >> 8);
                output[o + 3] = 255;
            }
        }
    }

    private static byte Clip(int v) => (byte)(v < 0 ? 0 : v > 255 ? 255 : v);
}
