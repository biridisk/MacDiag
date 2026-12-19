import Foundation
import IOKit.ps

/// El único modelo validado; en cualquier otro el informe lo dice.
let referenceModel = "Mac16,12"

struct PerfLevel: Codable {
    let name: String
    let cores: Int64
    let l2CacheBytes: Int64
}

struct SystemInfo: Codable {
    let model: String
    let modelValidated: Bool
    let chip: String
    let macosVersion: String
    let macosBuild: String
    let uptimeSeconds: Int64
    let physicalCores: Int64
    let perfLevels: [PerfLevel]
    let memoryBytes: Int64
}

func readSystem() throws -> SystemInfo {
    let model = try sysctlString("hw.model")
    let boot = try sysctlStruct("kern.boottime", as: timeval.self)
    let perfLevels = try (0..<sysctlInt("hw.nperflevels")).map { i in
        PerfLevel(name: try sysctlString("hw.perflevel\(i).name"),
                  cores: try sysctlInt("hw.perflevel\(i).physicalcpu"),
                  l2CacheBytes: try sysctlInt("hw.perflevel\(i).l2cachesize"))
    }
    return SystemInfo(model: model,
                      modelValidated: model == referenceModel,
                      chip: try sysctlString("machdep.cpu.brand_string"),
                      macosVersion: try sysctlString("kern.osproductversion"),
                      macosBuild: try sysctlString("kern.osversion"),
                      uptimeSeconds: Int64(Date().timeIntervalSince1970) - Int64(boot.tv_sec),
                      physicalCores: try sysctlInt("hw.physicalcpu"),
                      perfLevels: perfLevels,
                      memoryBytes: try sysctlInt("hw.memsize"))
}

struct PowerState: Codable {
    let source: String
    let lowPowerMode: Bool
    let thermalState: String
    /// nil si el equipo no tiene batería.
    let batteryPercent: Int?
}

/// Lo que durará la batería: según su propio medidor, al momento, o, si no lo da, según macOS, que tarda minutos.
func batteryTimeLeft(minutes: Int64?) -> String {
    let seconds = IOPSGetTimeRemainingEstimate()
    if seconds == kIOPSTimeRemainingUnlimited { return "Con cargador" }
    let estimate = seconds == kIOPSTimeRemainingUnknown ? nil : Int64(seconds / 60)
    return (minutes ?? estimate).map { "\($0 / 60) h \($0 % 60) min" } ?? "Calculando…"
}

func readPower() throws -> PowerState {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else {
        throw ProbeError("IOPSGetProvidingPowerSourceType no devolvió nada")
    }
    let sources = [kIOPMACPowerKey: "corriente", kIOPMBatteryPowerKey: "bateria", kIOPMUPSPowerKey: "sai"]
    let thermal: [ProcessInfo.ThermalState: String] = [.nominal: "nominal", .fair: "fair",
                                                       .serious: "serious", .critical: "critical"]
    let battery = (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? [])
        .compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        .first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
    var percent: Int?
    if let battery {
        guard let current = battery[kIOPSCurrentCapacityKey] as? Int,
              let max = battery[kIOPSMaxCapacityKey] as? Int, max > 0 else {
            throw ProbeError("la batería no da su carga (CurrentCapacity, MaxCapacity)")
        }
        percent = current * 100 / max
    }
    let process = ProcessInfo.processInfo
    return PowerState(source: sources[type] ?? type,
                      lowPowerMode: process.isLowPowerModeEnabled,
                      thermalState: thermal[process.thermalState] ?? "desconocido",
                      batteryPercent: percent)
}

struct MemoryState: Codable {
    let pressure: String
    let freePercent: Int64
    let pageSizeBytes: Int64
    let freePages: UInt64
    let activePages: UInt64
    let inactivePages: UInt64
    let wiredPages: UInt64
    let compressedPages: UInt64
    let swapUsedBytes: UInt64
    let swapTotalBytes: UInt64
    let swapins: UInt64
    let swapouts: UInt64
}

/// Cada llamada a `mach_host_self` suma una referencia al puerto: se pide una vez.
private let host = mach_host_self()

private func vmStatistics() throws -> vm_statistics64 {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { throw ProbeError("host_statistics64: kern_return \(kr)") }
    return stats
}

/// El reparto de Monitor de Actividad, en bytes.
struct MemoryUse {
    let apps, wired, compressed: Int64
    /// Archivos y memoria purgable: macOS la suelta al momento, así que no cuenta como ocupada.
    let cached: Int64
    var used: Int64 { apps + wired + compressed }
}

func readMemoryUse() throws -> MemoryUse {
    let stats = try vmStatistics(), page = try sysctlInt("hw.pagesize")
    let cached = Int64(stats.purgeable_count) + Int64(stats.external_page_count)
    let apps = [stats.active_count, stats.inactive_count, stats.speculative_count].map(Int64.init).reduce(0, +) - cached
    return MemoryUse(apps: apps * page, wired: Int64(stats.wire_count) * page,
                     compressed: Int64(stats.compressor_page_count) * page, cached: cached * page)
}

func readMemory() throws -> MemoryState {
    let stats = try vmStatistics()

    let level = try sysctlInt("kern.memorystatus_vm_pressure_level")
    let swap = try sysctlStruct("vm.swapusage", as: xsw_usage.self)
    return MemoryState(pressure: [1: "normal", 2: "warning", 4: "critical"][level] ?? "desconocido (\(level))",
                       freePercent: try sysctlInt("kern.memorystatus_level"),
                       pageSizeBytes: try sysctlInt("hw.pagesize"),
                       freePages: UInt64(stats.free_count),
                       activePages: UInt64(stats.active_count),
                       inactivePages: UInt64(stats.inactive_count),
                       wiredPages: UInt64(stats.wire_count),
                       compressedPages: UInt64(stats.compressor_page_count),
                       swapUsedBytes: swap.xsu_used,
                       swapTotalBytes: swap.xsu_total,
                       swapins: stats.swapins,
                       swapouts: stats.swapouts)
}
