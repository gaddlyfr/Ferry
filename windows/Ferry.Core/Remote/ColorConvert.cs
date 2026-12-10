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

    /// <summary>Obraz BGRA32 (np. zmapowana tekstura z Desktop Duplication, wiersze co <paramref name="srcStride"/>) → BGR24
    /// w rozmiarze docelowym (≤ źródło), z uśrednianiem pikseli z obszaru (jak HALFTONE w GDI). Na kilku rdzeniach.</summary>
    public static unsafe void ScaleBgraToBgr24(IntPtr src, int srcWidth, int srcHeight, int srcStride, byte[] dst, int width, int height, int dstStride)
    {
        // Granice obszarów źródła dla każdej kolumny / wiersza wyniku (co najmniej 1 piksel).
        var xs = new int[width + 1];
        var ys = new int[height + 1];
        for (int x = 0; x <= width; x++) xs[x] = (int)((long)x * srcWidth / width);
        for (int y = 0; y <= height; y++) ys[y] = (int)((long)y * srcHeight / height);
        for (int x = 0; x < width; x++) if (xs[x + 1] <= xs[x]) xs[x + 1] = Math.Min(srcWidth, xs[x] + 1);
        for (int y = 0; y < height; y++) if (ys[y + 1] <= ys[y]) ys[y + 1] = Math.Min(srcHeight, ys[y] + 1);
        byte* source = (byte*)src;
        bool same = width == srcWidth && height == srcHeight;
        Parallel.For(0, (height + Band - 1) / Band, band =>
        {
            for (int y = band * Band; y < Math.Min(height, (band + 1) * Band); y++)
            {
                fixed (byte* outRow0 = &dst[y * dstStride])
                {
                    byte* outRow = outRow0;
                    if (same)
                    {
                        byte* inRow = source + (long)y * srcStride;
                        for (int x = 0; x < width; x++)
                        {
                            outRow[x * 3] = inRow[x * 4];
                            outRow[x * 3 + 1] = inRow[x * 4 + 1];
                            outRow[x * 3 + 2] = inRow[x * 4 + 2];
                        }
                        continue;
                    }
                    int y0 = ys[y], y1 = ys[y + 1];
                    for (int x = 0; x < width; x++)
                    {
                        int x0 = xs[x], x1 = xs[x + 1], b = 0, g = 0, r = 0;
                        for (int sy = y0; sy < y1; sy++)
                        {
                            byte* p = source + (long)sy * srcStride + x0 * 4;
                            for (int sx = x0; sx < x1; sx++, p += 4) { b += p[0]; g += p[1]; r += p[2]; }
                        }
                        int n = (x1 - x0) * (y1 - y0), half = n / 2;
                        outRow[x * 3] = (byte)((b + half) / n);
                        outRow[x * 3 + 1] = (byte)((g + half) / n);
                        outRow[x * 3 + 2] = (byte)((r + half) / n);
                    }
                }
            }
        });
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
