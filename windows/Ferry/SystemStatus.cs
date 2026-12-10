using System.IO;
using System.Runtime.InteropServices;
using Ferry.Core;

namespace Ferry;

/// <summary>Stan tego komputera dla drugiego (bateria, procesor, pamięć, dysk systemowy, czas pracy).</summary>
public static class SystemStatus
{
    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_POWER_STATUS { public byte ACLineStatus, BatteryFlag, BatteryLifePercent, SystemStatusFlag; public int BatteryLifeTime, BatteryFullLifeTime; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MEMORYSTATUSEX
    {
        public uint dwLength, dwMemoryLoad;
        public ulong ullTotalPhys, ullAvailPhys, ullTotalPageFile, ullAvailPageFile, ullTotalVirtual, ullAvailVirtual, ullAvailExtendedVirtual;
    }

    [DllImport("kernel32.dll")] private static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS status);
    [DllImport("kernel32.dll")] private static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX status);
    [DllImport("kernel32.dll")] private static extern bool GetSystemTimes(out long idle, out long kernel, out long user);

    private static readonly object Lock = new();
    private static (long Idle, long Total)? _lastCpu;
    private static double _cpu;

    /// <summary>Zajętość procesora od poprzedniego wywołania (pierwsze — od uruchomienia systemu).</summary>
    private static double Cpu()
    {
        if (!GetSystemTimes(out var idle, out var kernel, out var user)) return _cpu;
        long total = kernel + user; // czas jądra zawiera bezczynność
        lock (Lock)
        {
            var (lastIdle, lastTotal) = _lastCpu ?? (0, 0);
            long dIdle = idle - lastIdle, dTotal = total - lastTotal;
            if (dTotal > 0) _cpu = Math.Clamp(1 - (double)dIdle / dTotal, 0, 1);
            _lastCpu = (idle, total);
            return _cpu;
        }
    }

    public static PeerStatus Read()
    {
        double? battery = null;
        bool charging = false;
        if (GetSystemPowerStatus(out var power) && (power.BatteryFlag & 128) == 0 && power.BatteryLifePercent <= 100)
        {
            battery = power.BatteryLifePercent / 100.0;
            charging = power.ACLineStatus == 1;
        }
        var memory = new MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<MEMORYSTATUSEX>() };
        double ram = GlobalMemoryStatusEx(ref memory) && memory.ullTotalPhys > 0 ? 1 - (double)memory.ullAvailPhys / memory.ullTotalPhys : 0;
        long free = 0, size = 0;
        try
        {
            var drive = new DriveInfo(Path.GetPathRoot(Environment.SystemDirectory) ?? "C:\\");
            free = drive.AvailableFreeSpace;
            size = drive.TotalSize;
        }
        catch (Exception) { /* dysk niedostępny */ }
        return new PeerStatus(battery, charging, Cpu(), ram, free, size, Environment.TickCount64 / 1000.0);
    }

    /// <summary>„82% · CPU 12% · RAM 61% · 120 GB wolne · 3 dni” — wiersz na karcie urządzenia.</summary>
    public static string Describe(PeerStatus s)
    {
        var parts = new List<string>();
        if (s.Battery is { } b) parts.Add($"{(s.Charging ? "⚡" : "")}{b * 100:0}%");
        parts.Add($"CPU {s.Cpu * 100:0}%");
        parts.Add($"RAM {s.Ram * 100:0}%");
        if (s.DiskTotal > 0) parts.Add($"{TransferVM.FormatBytes(s.DiskFree)} wolne");
        parts.Add(Uptime(s.Uptime));
        return string.Join(" · ", parts);
    }

    public static string Uptime(double seconds) => seconds switch
    {
        < 3600 => $"{Math.Max(1, (int)(seconds / 60))} min",
        < 86400 => $"{(int)(seconds / 3600)} h",
        _ => (int)(seconds / 86400) == 1 ? "1 dzień" : $"{(int)(seconds / 86400)} dni",
    };

}
