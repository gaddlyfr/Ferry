namespace Ferry.Core;

/// <summary>Przepływność H.264 z jakości i rozmiaru: ok. 4 / 8 / 16 Mbit/s dla 1080p (jak na Macu).</summary>
public static class H264Rates
{
    public static int BitsPerSecond(int width, int height, double quality, int fps)
    {
        double basis = 8_000_000.0 * width * height / (1920.0 * 1080);
        double qualityFactor = Math.Pow(2, (quality - 0.6) / 0.2);
        double fpsFactor = Math.Clamp(fps / 30.0, 0.5, 1.5);
        return (int)Math.Clamp(basis * qualityFactor * fpsFactor, 500_000, 40_000_000);
    }
}
