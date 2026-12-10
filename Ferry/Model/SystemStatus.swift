import Darwin
import Foundation
import IOKit.ps

/// Stan tego Maca dla drugiego komputera (PROTOCOL 7.1).
enum SystemStatus {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastTicks: (busy: UInt64, total: UInt64)?
    nonisolated(unsafe) private static var lastCPU: Double = 0

    static func read() -> PeerStatus {
        var status = PeerStatus(cpu: cpu(), ram: ram(), uptime: ProcessInfo.processInfo.systemUptime)
        if let (level, charging) = battery() {
            status.battery = level
            status.charging = charging
        }
        if let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                                  .volumeTotalCapacityKey]) {
            status.diskFree = values.volumeAvailableCapacityForImportantUsage ?? 0
            status.diskTotal = Int64(values.volumeTotalCapacity ?? 0)
        }
        return status
    }

    /// Poziom baterii 0…1 i czy jest podłączona do zasilania; nil = Mac bez baterii.
    static func battery() -> (Double, Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let onPower = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            return (min(1, Double(current) / Double(maximum)), onPower)
        }
        return nil
    }

    /// Zajętość procesora od poprzedniego odczytu (pierwszy — od uruchomienia systemu).
    static func cpu() -> Double {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        lock.lock()
        defer { lock.unlock() }
        guard result == KERN_SUCCESS else { return lastCPU }
        let user = UInt64(load.cpu_ticks.0), system = UInt64(load.cpu_ticks.1), idle = UInt64(load.cpu_ticks.2), nice = UInt64(load.cpu_ticks.3)
        let busy = user + system + nice
        let total = busy + idle
        let (lastBusy, lastTotal) = lastTicks ?? (0, 0)
        if total > lastTotal { lastCPU = min(max(Double(busy &- lastBusy) / Double(total - lastTotal), 0), 1) }
        lastTicks = (busy, total)
        return lastCPU
    }

    /// Zajęta pamięć (aktywna + przypięta + skompresowana) względem całej.
    static func ram() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard result == KERN_SUCCESS, total > 0 else { return 0 }
        let used = Double(UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * Double(vm_kernel_page_size)
        return min(max(used / total, 0), 1)
    }
}
