import Foundation

// Temperaturas por los sensores HID del SoC: API privada de IOKit, de solo lectura y sin root. Los símbolos
// se cargan por nombre para que su ausencia en otra versión de macOS sea «no disponible» y no un cierre.
// Nombres verificados en el Mac16,12 (17-dic-2026): «PMU tdieN» y «PMU2 tdieN» (die del SoC), «PMU tdevN»
// (encapsulado), «PMU tcal» (constante de calibración), «NAND CH0 temp» y «gas gauge battery».

struct TemperatureReading: Encodable {
    let name: String
    let celsius: Double
}

/// Sensores del die que más responden a cada bloque, medidos con `macdiag --estres` (dos pruebas, 18-dic-2026).
/// `PMU tdie6` responde a P y a la GPU por igual y queda fuera; los `PMU2 tdie*` suben todos igual; los núcleos
/// E no calientan lo bastante para localizarlos. En otros modelos no hay tabla: esos campos quedan vacíos.
private let blockSensors: [String: (pCores: Set<String>, gpu: Set<String>)] = [
    "Mac16,12": (pCores: ["PMU tdie1", "PMU tdie8"], gpu: ["PMU tdie2", "PMU tdie7"]),
]

struct Temperatures: Encodable {
    let socDieMaxC: Double?
    let socDieMeanC: Double?
    /// Cuántos sensores `PMU*/tdie*` entran en la máxima y la media.
    let socDieSensors: Int
    /// Solo en modelos con tabla de sensores (`blockSensors`).
    let pCoresMaxC: Double?
    let gpuMaxC: Double?
    let ssdC: Double?
    let batteryC: Double?
    let sensors: [TemperatureReading]
    /// Lecturas descartadas y por qué: servicios sin nombre, constantes de calibración y valores fuera de rango.
    let ignored: [String]
}

private typealias ClientCreate = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
private typealias ClientSetMatching = @convention(c) (CFTypeRef, CFDictionary) -> Void
private typealias ClientCopyServices = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
private typealias ServiceCopyProperty = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
private typealias ServiceCopyEvent = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
private typealias EventGetFloatValue = @convention(c) (CFTypeRef, Int32) -> Double

private let temperatureEventType: Int64 = 15  // kIOHIDEventTypeTemperature

/// Los sensores HID, con una sola conexión: abrirla cuesta más que leerlos. Lo usa un solo hilo a la vez.
final class TemperatureSensors: @unchecked Sendable {
    /// Los servicios dependen del cliente: tiene que seguir vivo mientras se leen.
    private let client: CFTypeRef
    private let services: [(name: String?, service: CFTypeRef)]
    private let copyEvent: ServiceCopyEvent
    private let floatValue: EventGetFloatValue

    init() throws {
        // IOKit ya está cargado: dlopen solo devuelve su handle, que no se cierra para no invalidar los símbolos.
        guard let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            throw ProbeError("dlopen de IOKit: \(dlerror().map { String(cString: $0) } ?? "sin detalle")")
        }
        let create = try symbol(iokit, "IOHIDEventSystemClientCreate", as: ClientCreate.self)
        let setMatching = try symbol(iokit, "IOHIDEventSystemClientSetMatching", as: ClientSetMatching.self)
        let copyServices = try symbol(iokit, "IOHIDEventSystemClientCopyServices", as: ClientCopyServices.self)
        let copyProperty = try symbol(iokit, "IOHIDServiceClientCopyProperty", as: ServiceCopyProperty.self)
        copyEvent = try symbol(iokit, "IOHIDServiceClientCopyEvent", as: ServiceCopyEvent.self)
        floatValue = try symbol(iokit, "IOHIDEventGetFloatValue", as: EventGetFloatValue.self)

        guard let client = create(kCFAllocatorDefault)?.takeRetainedValue() else {
            throw ProbeError("IOHIDEventSystemClientCreate no devolvió cliente")
        }
        // Página 0xff00, uso 5: los sensores de temperatura de Apple.
        setMatching(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        guard let found = copyServices(client)?.takeRetainedValue() as? [CFTypeRef] else {
            throw ProbeError("IOHIDEventSystemClientCopyServices no devolvió nada")
        }
        self.client = client
        services = found.map { (copyProperty($0, "Product" as CFString)?.takeRetainedValue() as? String, $0) }
            .sorted { ($0.0 ?? "") < ($1.0 ?? "") }
    }

    func read() throws -> Temperatures {
        try temperatures(services.map { name, service in
            let event = copyEvent(service, temperatureEventType, 0, 0)?.takeRetainedValue()
            return (name, event.map { floatValue($0, Int32(temperatureEventType << 16)) } ?? .nan)
        })
    }
}

func readTemperatures() throws -> Temperatures { try TemperatureSensors().read() }

/// De (nombre, °C) de cada sensor; nil en el nombre si el servicio no lo tiene.
private func temperatures(_ raw: [(name: String?, celsius: Double)]) throws -> Temperatures {
    guard !raw.isEmpty else { throw Unavailable(reason: "ningún sensor de temperatura HID en este equipo") }

    var sensors: [TemperatureReading] = []
    var ignored: [String] = []
    for (name, celsius) in raw {
        guard let name else {
            ignored.append("servicio sin nombre (\(celsius.isNaN ? "sin lectura" : "\(celsius) °C"))")
            continue
        }
        if name.hasSuffix(" tcal") {
            ignored.append("\(name): constante de calibración, no es una temperatura")
        } else if !(0...150).contains(celsius) {
            ignored.append("\(name): \(celsius.isNaN ? "sin lectura" : "\(celsius) °C, fuera de 0–150 °C")")
        } else {
            sensors.append(TemperatureReading(name: name, celsius: celsius))
        }
    }

    func values(_ match: (String) -> Bool) -> [Double] { sensors.filter { match($0.name) }.map(\.celsius) }
    let die = values { $0.hasPrefix("PMU") && $0.contains(" tdie") }
    let blocks = blockSensors[try sysctlString("hw.model")]
    return Temperatures(socDieMaxC: die.max(),
                        socDieMeanC: die.isEmpty ? nil : die.reduce(0, +) / Double(die.count),
                        socDieSensors: die.count,
                        pCoresMaxC: blocks.flatMap { table in values(table.pCores.contains).max() },
                        gpuMaxC: blocks.flatMap { table in values(table.gpu.contains).max() },
                        ssdC: values { $0.hasPrefix("NAND") }.max(),
                        batteryC: values { $0 == "gas gauge battery" }.max(),
                        sensors: sensors,
                        ignored: ignored)
}
