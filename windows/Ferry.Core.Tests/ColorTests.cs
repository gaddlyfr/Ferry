using Ferry.Core;
using Xunit;

namespace Ferry.Core.Tests;

public class ColorTests
{
    [Fact]
    public unsafe void ScaleBgraAveragesAreasAndCopiesAtFullSize()
    {
        // 4×2 BGRA: lewa połowa czarna, prawa biała, kolor (B,G,R) zależny od kolumny.
        const int sw = 4, sh = 2, sstride = sw * 4 + 8;
        var src = new byte[sstride * sh];
        for (int y = 0; y < sh; y++)
            for (int x = 0; x < sw; x++)
            {
                int i = y * sstride + x * 4;
                byte v = x < 2 ? (byte)0 : (byte)255;
                src[i] = v; src[i + 1] = (byte)(x * 10); src[i + 2] = 7; src[i + 3] = 255;
            }
        var half = new byte[2 * 3 + 2]; // 2×1, wiersz co 8 B
        fixed (byte* p = src) ColorConvert.ScaleBgraToBgr24((IntPtr)p, sw, sh, sstride, half, 2, 1, 8);
        Assert.Equal(new byte[] { 0, 5, 7, 255, 25, 7 }, half[..6]); // średnie 2×2: G = (0+10)/2, (20+30)/2
        var full = new byte[sw * 3 * sh];
        fixed (byte* p = src) ColorConvert.ScaleBgraToBgr24((IntPtr)p, sw, sh, sstride, full, sw, sh, sw * 3);
        Assert.Equal(new byte[] { 0, 0, 7, 0, 10, 7, 255, 20, 7, 255, 30, 7 }, full[..12]);
        // Duży obraz (kilka pasów, skala niecałkowita): jednolity kolor zostaje dokładnie ten sam.
        const int bw = 2560, bh = 1440;
        var big = new byte[bw * 4 * bh];
        for (int i = 0; i < big.Length; i += 4) { big[i] = 30; big[i + 1] = 120; big[i + 2] = 220; }
        var scaled = new byte[1920 * 3 * 1080];
        fixed (byte* p = big) ColorConvert.ScaleBgraToBgr24((IntPtr)p, bw, bh, bw * 4, scaled, 1920, 1080, 1920 * 3);
        for (int i = 0; i < scaled.Length; i += 3) Assert.True(scaled[i] == 30 && scaled[i + 1] == 120 && scaled[i + 2] == 220);
    }

    [Fact]
    public void ParallelConversionMatchesSingleThreaded()
    {
        const int w = 1282, h = 724, stride = 1282 * 3 + 2; // nie wielokrotność pasa, wiersze z dopełnieniem
        var bgr = new byte[stride * h];
        new Random(7).NextBytes(bgr);
        byte[] serial = new byte[w * h * 3 / 2], parallel = new byte[w * h * 3 / 2];
        ColorConvert.Bgr24ToNv12(bgr.AsSpan(), w, h, stride, serial.AsSpan());
        ColorConvert.Bgr24ToNv12(bgr, w, h, stride, parallel);
        Assert.Equal(serial, parallel);
        byte[] back1 = new byte[w * h * 4], back2 = new byte[w * h * 4];
        ColorConvert.Nv12ToBgra32(serial.AsSpan(), w, h, w, w * h, back1.AsSpan());
        ColorConvert.Nv12ToBgra32(serial, w, h, w, w * h, back2);
        Assert.Equal(back1, back2);
    }

    [Fact]
    public void Bgr24ToNv12AndBackKeepsColors()
    {
        int w = 64, h = 32, stride = w * 3 + 4; // wiersze z wyrównaniem jak w Bitmap
        var bgr = new byte[stride * h];
        // Kolorowe bloki 2×2 (kolory w obrębie bloku jednakowe — chroma bez strat podpróbkowania).
        var rng = new Random(7);
        for (int by = 0; by < h; by += 2)
            for (int bx = 0; bx < w; bx += 2)
            {
                byte b = (byte)rng.Next(256), g = (byte)rng.Next(256), r = (byte)rng.Next(256);
                for (int dy = 0; dy < 2; dy++)
                    for (int dx = 0; dx < 2; dx++)
                    {
                        int i = (by + dy) * stride + (bx + dx) * 3;
                        bgr[i] = b; bgr[i + 1] = g; bgr[i + 2] = r;
                    }
            }
        var nv12 = new byte[w * h * 3 / 2];
        ColorConvert.Bgr24ToNv12(bgr, w, h, stride, nv12);
        var bgra = new byte[w * h * 4];
        ColorConvert.Nv12ToBgra32(nv12, w, h, w, w * h, bgra);
        int worst = 0;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
                for (int c = 0; c < 3; c++)
                    worst = Math.Max(worst, Math.Abs(bgr[y * stride + x * 3 + c] - bgra[(y * w + x) * 4 + c]));
        Assert.True(worst <= 6, $"największa różnica {worst}");
        Assert.All(Enumerable.Range(0, w * h), i => Assert.Equal(255, bgra[i * 4 + 3]));
    }

    [Fact]
    public void KnownColors()
    {
        var nv12 = new byte[2 * 2 * 3 / 2];
        ColorConvert.Bgr24ToNv12(new byte[] { 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255 }, 2, 2, 6, nv12);
        Assert.Equal(235, nv12[0]); // biel w zakresie ograniczonym
        Assert.Equal(128, nv12[4]);
        Assert.Equal(128, nv12[5]);
    }
}
