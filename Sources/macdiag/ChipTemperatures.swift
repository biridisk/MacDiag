import Foundation

// Temperatura media de la CPU y de la GPU por el SMC: solo lee claves, sin root. Sigue a los núcleos mucho más de cerca
// que los sensores HID (10 s de carga, 18-dic-2026: 68 °C frente a 45 °C) y cuesta treinta veces menos.

/// Claves de cada bloque por chip: un sensor por núcleo. Sus medias coinciden con las de Stats.
private let chipKeys: [String: (cpu: [String], gpu: [String])] = [
    "Apple M4": (cpu: ["Te05", "Te09", "Te0H", "Te0S", "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e"],
                 gpu: ["Tg0G", "Tg0H", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]),
]

/// Lo usa un solo hilo a la vez.
final class ChipTemperatures: @unchecked Sendable {
    private let smc: SMC
    private let keys: (cpu: [String], gpu: [String])

    init() throws {
        let chip = try sysctlString("machdep.cpu.brand_string")
        guard let keys = chipKeys[chip] else { throw Unavailable(reason: "no se conocen los sensores del \(chip)") }
        self.keys = keys
        smc = try SMC()
    }

    func read() throws -> (cpu: Double, gpu: Double) { (try mean(keys.cpu), try mean(keys.gpu)) }

    /// El sensor más caliente de la CPU y la GPU.
    func hottest() throws -> Double { try values(keys.cpu + keys.gpu).reduce(0, max) }

    private func mean(_ keys: [String]) throws -> Double {
        let values = try values(keys)
        return values.reduce(0, +) / Double(values.count)
    }

    private func values(_ keys: [String]) throws -> [Double] {
        let values = keys.compactMap(smc.float).filter { (1...150).contains($0) }
        guard !values.isEmpty else { throw ProbeError("el SMC no da ninguna temperatura de \(keys[0])…") }
        return values
    }
}
