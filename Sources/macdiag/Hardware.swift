import Foundation
import Metal

// Batería, GPU y SSD: fuentes públicas que no necesitan sudo.

struct Battery: Encodable {
    let cycleCount: Int64
    let designCapacityMah: Int64
    let rawMaxCapacityMah: Int64?
    let nominalChargeCapacityMah: Int64?
    let maxCapacityPercent: Int64?
    let temperatureC: Double?
    let voltageMv: Int64?
    var amperageMa: Int64?
    var isCharging: Bool?
    let externalConnected: Bool?
    let designCycleCount: Int64?
    let cellVoltagesMv: [Int64]?
    let lifetimeMaxC: Int64?
    let lifetimeMinC: Int64?
    /// nil sin cargador.
    let adapterWatts: Int64?
    /// Consumo de todo el equipo.
    let systemLoadMw: Int64?
}

/// Solo se copian claves con números de estado: series y `ManufacturerData` nunca salen del diccionario.
func readBattery() throws -> Battery {
    let props = try ioProperties(ofClass: "AppleSmartBattery")
    guard let cycleCount = ioInt(props, "CycleCount"), let designCapacity = ioInt(props, "DesignCapacity") else {
        throw ProbeError("AppleSmartBattery sin CycleCount o DesignCapacity: ¿ha cambiado el formato?")
    }
    let data = props["BatteryData"] as? [String: Any] ?? [:]
    let lifetime = data["LifetimeData"] as? [String: Any] ?? [:]
    return Battery(cycleCount: cycleCount,
                   designCapacityMah: designCapacity,
                   rawMaxCapacityMah: ioInt(props, "AppleRawMaxCapacity"),
                   nominalChargeCapacityMah: ioInt(props, "NominalChargeCapacity"),
                   maxCapacityPercent: ioInt(props, "MaxCapacity"),
                   temperatureC: ioInt(props, "Temperature").map { Double($0) / 100 },
                   voltageMv: ioInt(props, "Voltage"),
                   amperageMa: ioInt(props, "Amperage"),
                   isCharging: props["IsCharging"] as? Bool,
                   externalConnected: props["ExternalConnected"] as? Bool,
                   designCycleCount: ioInt(props, "DesignCycleCount9C"),
                   cellVoltagesMv: (data["CellVoltage"] as? [NSNumber])?.map(\.int64Value),
                   lifetimeMaxC: ioInt(lifetime, "MaximumTemperature"),
                   lifetimeMinC: ioInt(lifetime, "MinimumTemperature"),
                   adapterWatts: ioInt(props["AdapterDetails"] as? [String: Any] ?? [:], "Watts"),
                   systemLoadMw: ioInt(props["PowerTelemetryData"] as? [String: Any] ?? [:], "SystemLoad"))
}

struct GPU: Encodable {
    let model: String?
    let cores: Int64?
    /// nil si no hay dispositivo Metal.
    let metal3: Bool?
    /// `recoveryCount` cuenta los reinicios de la GPU.
    let performanceStatistics: [String: Int64]
}

func readGPU() throws -> GPU {
    let props = try ioProperties(ofClass: "IOAccelerator")
    return GPU(model: props["model"] as? String,
               cores: ioInt(props, "gpu-core-count"),
               metal3: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal3),
               performanceStatistics: try readGPUStatistics())
}

/// Solo los contadores: las demás propiedades de la GPU no cambian y leerlas todas cuesta mucho más.
func readGPUStatistics() throws -> [String: Int64] {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
    guard service != IO_OBJECT_NULL else { throw Unavailable(reason: "no hay ningún servicio IOAccelerator en este equipo") }
    defer { IOObjectRelease(service) }
    guard let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? [String: Any] else { throw ProbeError("IOAccelerator sin PerformanceStatistics") }
    return stats.compactMapValues { ($0 as? NSNumber)?.int64Value }
}

/// Lo leído y escrito por el SSD interno desde el arranque.
struct DiskBytes {
    let read, written: Int64
}

/// Ni los discos externos ni las imágenes montadas.
func readDiskBytes() throws -> DiskBytes {
    var iterator: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator)
    guard kr == KERN_SUCCESS else { throw ProbeError("IOBlockStorageDriver: kern_return \(kr)") }
    defer { IOObjectRelease(iterator) }
    while case let driver = IOIteratorNext(iterator), driver != IO_OBJECT_NULL {
        defer { IOObjectRelease(driver) }
        let connection = IORegistryEntrySearchCFProperty(
            driver, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? [String: Any]
        guard connection?["Physical Interconnect Location"] as? String == "Internal" else { continue }
        let statistics = IORegistryEntryCreateCFProperty(driver, "Statistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] ?? [:]
        guard let read = ioInt(statistics, "Bytes (Read)"), let written = ioInt(statistics, "Bytes (Write)") else {
            throw ProbeError("el SSD interno no da los bytes leídos y escritos")
        }
        return DiskBytes(read: read, written: written)
    }
    throw Unavailable(reason: "no se encuentra el SSD interno")
}

/// Lo que ha pasado por una interfaz de red. macOS lo da en 32 bits: al llegar a 4 GB vuelve a cero.
struct NetworkBytes {
    let received, sent: UInt32
}

/// Wifi y Ethernet, por nombre. Lo que va por una VPN pasa también por ellas: contarla sería contarlo dos veces.
func readNetworkBytes() throws -> [String: NetworkBytes] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { throw ProbeError("getifaddrs: \(String(cString: strerror(errno)))") }
    defer { freeifaddrs(first) }
    var found: [String: NetworkBytes] = [:]
    for interface in sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
        let name = String(cString: interface.ifa_name)
        guard name.hasPrefix("en"), interface.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
              let data = interface.ifa_data?.assumingMemoryBound(to: if_data.self).pointee else { continue }
        found[name] = NetworkBytes(received: data.ifi_ibytes, sent: data.ifi_obytes)
    }
    return found
}

struct SSD: Codable {
    let model: String?
    let firmware: String?
    let smartPassed: Bool
    /// Bits del código de salida de smartctl a partir del 2, ya traducidos: avisos sobre el disco.
    let smartctlWarnings: [String]
    let health: [String: Int64]
}

/// Bits 2 a 7 del código de salida de smartctl (los bits 0 y 1 significan que no llegó a leer el disco).
private let smartctlBits: [(bit: Int32, meaning: String)] = [
    (2, "falló algún comando SMART o hay un error de suma de comprobación"),
    (3, "SMART indica que el disco está fallando"),
    (4, "algún atributo de prefallo está en su umbral o por debajo"),
    (5, "algún atributo estuvo en su umbral en el pasado"),
    (6, "el registro de errores del disco contiene errores"),
    (7, "el registro de autopruebas contiene errores"),
]

/// Solo identidad, salud y atributos. Nunca `-t`, `-s` ni `-o`; tampoco `-a`: pide el registro de errores,
/// que el controlador de Apple rechaza y deja un falso `NVMeStatus=0x109` en el registro del kernel.
func readSSD() throws -> SSD {
    let candidates = ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl"]
    guard let smartctl = candidates.first(where: FileManager.default.isExecutableFile) else {
        throw Unavailable(reason: "smartctl no está instalado (brew install smartmontools)")
    }
    let result = try run([smartctl, "-j", "-i", "-H", "-A", "disk0"], timeout: 30)
    guard result.status & 0b11 == 0,
          let json = try JSONSerialization.jsonObject(with: result.stdout) as? [String: Any] else {
        throw ProbeError("smartctl salió con \(result.status): \(result.stderr.prefix(200))")
    }
    guard let log = json["nvme_smart_health_information_log"] as? [String: Any],
          let passed = (json["smart_status"] as? [String: Any])?["passed"] as? Bool else {
        throw ProbeError("smartctl sin registro de salud NVMe o sin smart_status: ¿ha cambiado el formato?")
    }
    var health = log.compactMapValues { ($0 as? NSNumber)?.int64Value }
    health["nsid"] = nil
    return SSD(model: json["model_name"] as? String,
               firmware: json["firmware_version"] as? String,
               smartPassed: passed,
               smartctlWarnings: smartctlBits.filter { result.status & (1 << $0.bit) != 0 }.map(\.meaning),
               health: health)
}
