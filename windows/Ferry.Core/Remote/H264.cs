namespace Ferry.Core;

/// <summary>Pomocnicze dla H.264 Annex B.</summary>
public static class H264
{
    /// <summary>Typy jednostek NAL w strumieniu Annex B.</summary>
    public static IEnumerable<int> NalTypes(byte[] data)
    {
        for (int i = 0; i + 3 < data.Length; i++)
            if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1)
            {
                yield return data[i + 3] & 0x1F;
                i += 2;
            }
    }

    /// <summary>Czy klatka zawiera SPS (7) i PPS (8).</summary>
    public static bool HasParameterSets(byte[] data)
    {
        var types = NalTypes(data).ToHashSet();
        return types.Contains(7) && types.Contains(8);
    }
}
