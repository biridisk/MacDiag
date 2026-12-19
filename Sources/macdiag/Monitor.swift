import Foundation

// La vigilancia de cada segundo durante una prueba y cuándo es seguro seguir.

/// Límite de los sensores HID del die. Con carga sostenida no pasan de 87 °C en el Mac de referencia.
private let dieLimitC = 100.0
/// Límite del núcleo más caliente. El chip se regula solo en torno a 109 °C (10 min de carga, 19-dic-2026): por encima de
/// este valor, la regulación no está funcionando.
let coreLimitC = 115.0
/// Segundos seguidos sin temperatura del die que se toleran con carga.
private let maxBlindSeconds = 5

/// Lo que impide empezar o seguir con carga; nil si todo está bien.
func safetyProblem(_ power: PowerState, thermalAllowed: Set<String>) -> AbortReason? {
    if power.source != "corriente" { return AbortReason(cause: .conditions, text: "el cargador no está enchufado") }
    if !thermalAllowed.contains(power.thermalState) {
        return AbortReason(cause: .thermal, text: "el Mac está caliente (estado térmico «\(power.thermalState)»)")
    }
    if let percent = power.batteryPercent, percent < 50 {
        return AbortReason(cause: .conditions, text: "batería al \(percent) % (hace falta el 50 %)")
    }
    return nil
}

struct Tick: Codable {
    /// Segundos desde el inicio de la prueba.
    let t: Double
    let step: String
    let thermalState: String?
    let powerSource: String?
    let batteryPercent: Int?
    let socDieMaxC: Double?
    /// El núcleo más caliente; nil si no se conocen los sensores de este chip.
    let coreMaxC: Double?
    /// Solo si el monitor vigila la memoria.
    let memoryPressure: String?
    /// Cada sensor; nil en las pruebas largas, que solo guardan la máxima del die.
    let temperatures: [String: Double]?
    /// Por qué no hay temperatura del die en este segundo.
    let temperatureError: String?
}

/// Segundos que el Mac ha pasado dormido desde que arrancó: un reloj cuenta el reposo y el otro no.
private func secondsAsleep() -> Double {
    let total = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    return Double(Int64(total) - Int64(awake)) / 1e9
}

/// Lee energía y temperaturas cada segundo en su propio hilo y aborta la carga si deja de ser seguro, si no se puede
/// vigilar o si el Mac se duerme (ese tiempo no es de prueba).
final class Monitor: @unchecked Sendable {
    private let startedAt: Date
    private let abort: Abort
    private let watchMemory: Bool
    private let keepSensors: Bool
    private let chip = Result { try ChipTemperatures() }
    private let asleepAtStart = secondsAsleep()
    private let lock = NSLock()
    private var ticks: [Tick] = []
    private var currentStep = ""
    private var finished = false
    private var lastTick = ProcessInfo.processInfo.systemUptime

    var step: String {
        get { lock.withLock { currentStep } }
        set { lock.withLock { currentStep = newValue } }
    }

    init(startedAt: Date, abort: Abort, watchMemory: Bool, keepSensors: Bool) {
        self.startedAt = startedAt
        self.abort = abort
        self.watchMemory = watchMemory
        self.keepSensors = keepSensors
        Thread { [self] in
            var blindSeconds = 0
            while !lock.withLock({ finished }) {
                let tick = read()
                blindSeconds = tick.temperatureError == nil ? 0 : blindSeconds + 1
                if blindSeconds >= maxBlindSeconds {
                    abort.set(.blind, "\(blindSeconds) s seguidos sin la temperatura del die")
                }
                lock.withLock {
                    ticks.append(tick)
                    lastTick = ProcessInfo.processInfo.systemUptime
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }.start()
    }

    private func read() -> Tick {
        let asleep = secondsAsleep() - asleepAtStart
        if asleep > 1 { abort.set(.conditions, "el Mac ha estado dormido \(num(asleep)) s") }

        var temperatureError: String?
        var temperatures: Temperatures?
        do {
            temperatures = try readTemperatures()
            if temperatures?.socDieMaxC == nil { temperatureError = "ningún sensor del die da lectura" }
        } catch { temperatureError = describe(error) }
        if let hottest = temperatures?.socDieMaxC, hottest >= dieLimitC {
            abort.set(.thermal, "die a \(num(hottest, 1)) °C (límite \(num(dieLimitC)) °C)")
        }

        var hottestCore: Double?
        do { hottestCore = try chip.get().hottest() } catch is Unavailable {
            // No se conocen los sensores de este chip: quedan los HID.
        } catch { temperatureError = describe(error) }
        // Dos segundos seguidos: una lectura suelta puede ser falsa.
        if let hottestCore, let previous = current.last?.coreMaxC, min(hottestCore, previous) >= coreLimitC {
            abort.set(.thermal, "un núcleo a \(num(hottestCore, 1)) °C (límite \(num(coreLimitC)) °C)")
        }

        var memoryPressure: String?
        if watchMemory {
            do {
                let pressure = try readMemory().pressure
                memoryPressure = pressure
                if pressure != "normal" { abort.set(.conditions, "presión de memoria \(pressure)") }
            } catch { abort.set(.blind, "no se puede leer la presión de memoria: \(describe(error))") }
        }

        var power: PowerState?
        do {
            let current = try readPower()
            power = current
            if let problem = safetyProblem(current, thermalAllowed: ["nominal", "fair"]) {
                abort.set(problem.cause, problem.text)
            }
        } catch { abort.set(.blind, "no se puede leer el estado de energía: \(describe(error))") }

        let sensors = keepSensors
            ? Dictionary((temperatures?.sensors ?? []).map { ($0.name, $0.celsius) }, uniquingKeysWith: max) : nil
        return Tick(t: Date().timeIntervalSince(startedAt), step: step, thermalState: power?.thermalState,
                    powerSource: power?.source, batteryPercent: power?.batteryPercent,
                    socDieMaxC: temperatures?.socDieMaxC, coreMaxC: hottestCore, memoryPressure: memoryPressure, temperatures: sensors,
                    temperatureError: temperatureError)
    }

    /// Sin contar el tiempo que el Mac haya pasado dormido.
    var secondsSinceLastTick: Double { lock.withLock { ProcessInfo.processInfo.systemUptime - lastTick } }

    var current: [Tick] { lock.withLock { ticks } }

    func finish() -> [Tick] {
        lock.withLock {
            finished = true
            return ticks
        }
    }
}
