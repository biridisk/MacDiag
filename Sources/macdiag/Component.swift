import Foundation

// Los componentes del Mac: qué se lee de cada uno al momento y qué hallazgos del informe le tocan.

enum Component: String, CaseIterable, Codable {
    case soc = "SoC", memory = "Memoria", battery = "Batería", ssd = "SSD", network = "Red", system = "Sistema"

    /// Componente del área de un hallazgo; lo que no es de una pieza concreta (panics, apagados, registro) es del sistema.
    init(area: String) {
        switch area {
        case "CPU y GPU", "Neural Engine", "Energía": self = .soc
        case "Memoria": self = .memory
        case "Batería": self = .battery
        case "SSD": self = .ssd
        default: self = .system
        }
    }

    var secondsBetweenReadings: Double {
        switch self {
        case .soc, .memory, .ssd, .network: 1
        case .battery: 2
        case .system: 60
        }
    }

    /// Devuelve la función que lee el componente: crearla es lo caro, así que se conserva. Sin `detailed` no se lee ni se
    /// monta lo que solo enseña «Detalles».
    func makeReader(detailed: Bool) -> @Sendable () -> LiveReading {
        switch self {
        case .soc:
            let reader = SoCReader(detailed: detailed)
            return { reader.read() }
        case .memory: return { memoryReading(detailed: detailed) }
        case .battery:
            let reader = BatteryReader()
            return { reader.read(detailed: detailed) }
        case .ssd:
            let reader = SSDReader(detailed: detailed)
            return { reader.read() }
        case .network:
            let reader = NetworkReader()
            return { reader.read() }
        case .system: return systemReading
        }
    }
}

struct Indicator {
    let name: String
    /// nil si el equipo no lo da.
    let value: String?
    var note: String? = nil
    /// Por qué es preocupante; nil si está bien o si solo informa.
    var problem: String? = nil
}

struct IndicatorGroup {
    let title: String
    let indicators: [Indicator]
    var problems: [String] { indicators.compactMap(\.problem) }
}

/// Un porcentaje que se dibuja como nivel.
struct Gauge {
    let name: String
    let percent: Double
}

/// Una tarjeta: el nivel, los valores que cambian a cada momento, los que cambian despacio y todo lo demás.
struct LiveCard {
    enum Kind: String { case cpu = "CPU", gpu = "GPU", memory = "Memoria", battery = "Batería", ssd = "SSD", system = "Sistema"
        case power = "Potencia", ane = "ANE", network = "Red", apps = "Apps con más memoria"
    }
    let kind: Kind
    var gauge: Gauge? = nil
    /// En la de potencia y la del ANE, lo que gasta: se enseña en vez del porcentaje.
    var watts: Double? = nil
    /// De qué se compone el nivel, si se sabe: cada parte sobre el mismo total.
    var parts: [Gauge] = []
    /// El dibujo del chip: los núcleos P y los E, o la pieza entera si macOS no da el uso de cada núcleo.
    var blocks: [[Gauge]] = []
    var live: [Indicator] = []
    var slow: [Indicator] = []
    /// Solo en «Detalles».
    var groups: [IndicatorGroup] = []
    /// Lo que enseña la barra de menús: el dato principal y el secundario.
    var bar = BarValues()
}

struct BarValues: Equatable {
    var main = "—", second = "—"
}

struct LiveReading {
    var cards: [LiveCard] = []
    /// Datos que salen de esta lectura pero van en la tarjeta de otra.
    var additions: [LiveCard.Kind: [Indicator]] = [:]
    /// Fuentes que no se han podido leer y por qué.
    var failures: [String] = []

    /// Lee una fuente; si falla, lo apunta.
    fileprivate mutating func read<T>(_ what: String, _ body: () throws -> T) -> T? {
        do { return try body() } catch {
            failures.append("\(what): \(describe(error))")
            return nil
        }
    }
}

// MARK: Formatos

func grouped(_ value: Int64) -> String { value.formatted(.number.locale(Locale(identifier: "es_ES"))) }
func gigabytes(_ bytes: Double) -> String { num(bytes / 1_073_741_824, 1) + " GB" }
private func megabytes(_ bytes: Int64) -> String { "\(num(Double(bytes) / 1_048_576, 1)) MB" }
private func celsius(_ value: Double?) -> String? { value.map { num($0, 1) + " °C" } }
private func speed(_ bytesPerSecond: Double, decimals: Int = 1) -> String { num(bytesPerSecond / 1e6, decimals) + " MB/s" }
private func percent(_ value: Double) -> String { num(value) + " %" }

/// Lo que da un contador entre dos lecturas seguidas; nil en la primera y tras una pausa.
private struct Interval<Value> {
    private var last: (value: Value, at: TimeInterval)?

    mutating func advance(to value: Value) -> (from: Value, seconds: Double)? {
        let now = ProcessInfo.processInfo.systemUptime
        defer { last = (value, now) }
        return last.flatMap { now - $0.at < 3 ? ($0.value, now - $0.at) : nil }
    }
}

// MARK: SoC

/// macOS no da el uso del Neural Engine: se enseñan sus vatios, y este es el alto de su dibujo (a pleno rendimiento, unos 6).
private let aneScaleWatts = 8.0

private final class SoCReader: @unchecked Sendable {
    private let sampler = Result { try SoCSampler() }
    private let chip = Result { try ChipTemperatures() }
    private let smc = Result { try SMC() }
    private let cores = CoreCounts()
    private let details: SoCDetails?

    private var readAt: ContinuousClock.Instant?

    init(detailed: Bool) { details = detailed ? SoCDetails() : nil }

    func read() -> LiveReading {
        // La primera vez y tras una pausa se mide un rato corto: si no, saldría la media de todo el tiempo parado.
        if readAt.map({ .now - $0 > .seconds(3) }) ?? true {
            _ = try? sampler.get().read()  // solo pone el contador a cero; si falla, lo dice la lectura de abajo
            Thread.sleep(forTimeInterval: 0.2)
        }
        readAt = .now
        return socReading(sampler, chip, smc, cores, details)
    }
}

/// Cuántos núcleos tienen la GPU y el Neural Engine; nil si el equipo no lo dice. macOS no da el uso de cada uno.
private struct CoreCounts {
    let gpu = (try? ioProperties(ofClass: "IOAccelerator")).flatMap { ioInt($0, "gpu-core-count") }
    let ane = ((try? ioProperties(ofClass: "H11ANEIn"))?["DeviceProperties"] as? [String: Any])
        .flatMap { ioInt($0, "ANEDevicePropertyNumANECores") }
}

/// Lo que solo enseña «Detalles»: los sensores, que cambian, y lo fijo, que se lee una vez.
private struct SoCDetails {
    let sensors = Result { try TemperatureSensors() }
    let gpu = Result { try readGPU() }
    let characteristics = Result { chipGroup(try readSystem()) }
}

private func socReading(_ sampler: Result<SoCSampler, Error>, _ chip: Result<ChipTemperatures, Error>,
                        _ smc: Result<SMC, Error>, _ cores: CoreCounts, _ details: SoCDetails?) -> LiveReading {
    var reading = LiveReading()
    let activity = reading.read("Uso y potencia del chip") { try sampler.get().read() }
    let celsiusNow = reading.read("Temperatura de la CPU y la GPU") { try chip.get().read() }
    let gpuStatistics = reading.read("GPU", readGPUStatistics) ?? [:]
    if activity?.watts.isEmpty == true { reading.failures.append("Potencia: macOS no actualiza los contadores de energía") }

    func use(_ cores: [SoCActivity.Unit]?) -> String? {
        guard let activity, let cores, let mean = activity.mean(cores) else { return nil }
        return percent(mean) + (activity.meanMhz(cores).map { " · \(num($0)) MHz" } ?? "")
    }
    var cpuCard = LiveCard(kind: .cpu, gauge: activity?.cpuPercent.map { Gauge(name: "CPU", percent: $0) })
    cpuCard.blocks = [activity?.performanceCores, activity?.efficiencyCores].compactMap { cores in
        cores?.map { Gauge(name: coreName($0), percent: $0.activePercent) }
    }
    cpuCard.live = [
        Indicator(name: "Temperatura", value: celsius(celsiusNow?.cpu), note: "Media de los núcleos."),
        Indicator(name: "Núcleos P", value: use(activity?.performanceCores), note: "De rendimiento."),
        Indicator(name: "Núcleos E", value: use(activity?.efficiencyCores), note: "De eficiencia."),
    ]
    cpuCard.bar = BarValues(main: num(activity?.cpuPercent) + " %", second: num(celsiusNow?.cpu) + "°")

    var gpuCard = LiveCard(kind: .gpu, gauge: activity?.gpu.map { Gauge(name: "GPU", percent: $0.activePercent) })
    // El uso de sus etapas (Tiler y Renderer), que macOS sí da, no cuenta el cálculo.
    func wholeBlock(_ count: Int64?, _ gauge: Gauge?) -> [[Gauge]] {
        gauge.map { [[Gauge(name: count.map { "\($0) núcleos" } ?? $0.name, percent: $0.percent)]] } ?? []
    }
    gpuCard.blocks = wholeBlock(cores.gpu, gpuCard.gauge)
    gpuCard.live = [
        Indicator(name: "Temperatura", value: celsius(celsiusNow?.gpu), note: "Media de la GPU."),
        Indicator(name: "Frecuencia", value: activity?.gpu.map { $0.mhz.map { num($0) + " MHz" } ?? "Parada" }),
        Indicator(name: "Memoria", value: gpuStatistics["In use system memory"].map(megabytes), note: "En uso."),
    ]
    gpuCard.bar = BarValues(main: num(activity?.gpu?.activePercent) + " %", second: num(celsiusNow?.gpu) + "°")
    if let details {
        let temperatures = reading.read("Sensores") { try details.sensors.get().read() }
        let characteristics = reading.read("Características", details.characteristics.get)
        cpuCard.groups = [activity.map(processorGroup), temperatures.map(temperatureGroup), characteristics].compactMap { $0 }
        let gpu = reading.read("Características de la GPU", details.gpu.get)
        gpuCard.groups = [gpuGroup(gpu, gpuStatistics, activity?.gpu)]
    }
    func traffic(_ channel: String, note: String) -> [Indicator] {
        [("Lectura", "RD"), ("Escritura", "WR")].map { name, way in
            Indicator(name: name, value: activity?.memoryTraffic["\(channel) \(way)"].map { num($0 / 1e9, 1) + " GB/s" }, note: note)
        }
    }
    let aneWatts = activity?.watts["ANE"]
    let aneLevel = aneWatts.map { Gauge(name: "Consumo, de 0 a \(num(aneScaleWatts)) W", percent: min($0 / aneScaleWatts, 1) * 100) }
    let ane = LiveCard(kind: .ane, gauge: aneLevel, watts: aneWatts, blocks: wholeBlock(cores.ane, aneLevel),
                       live: [Indicator(name: "Tareas", value: activity?.aneTasksPerSecond.map { num($0) + "/s" })]
                           + traffic("ANE DCS", note: "De la RAM."))
    reading.additions[.memory] = traffic("DCS", note: "Toda la que pasa entre la RAM y el chip.")
    let wholeMac = reading.read("Potencia de todo el Mac", smc.get)?.float("PSTR").flatMap { (0.1...1000).contains($0) ? $0 : nil }
    var power = powerCard(activity?.watts ?? [:], wholeMac: wholeMac)
    if details != nil, let activity { power.groups = [powerGroup(activity.watts)] }
    reading.cards = [cpuCard, gpuCard, ane, power]
    return reading
}

/// Todo lo que gasta el Mac y en qué se va. CPU, GPU y Neural Engine, con sus colores, son las partes del nivel.
private func powerCard(_ watts: [String: Double], wholeMac: Double?) -> LiveCard {
    func sum(_ channels: String...) -> Double? {
        let found = channels.compactMap { watts[$0] }
        return found.isEmpty ? nil : found.reduce(0, +)
    }
    let main = [("CPU", sum("CPU Energy")), ("GPU", sum("GPU Energy")), ("ANE", sum("ANE"))]
    let others = [("Motor de vídeo", sum("AVE", "VDEC", "MSR"), "Codifica y descodifica vídeo. No es la GPU."),
                  ("Memoria", sum("DRAM"), "Los chips de memoria."),
                  ("Control de pantalla", sum("DISP", "DISPEXT"), "La parte del chip, sin la luz del panel.")]
    let known = (main.map(\.1) + others.map(\.1)).compactMap { $0 }.reduce(0, +)
    func text(_ value: Double?) -> String? { value.map { num($0, 2) + " W" } }
    var card = LiveCard(kind: .power, watts: wholeMac)
    if let wholeMac {
        // Cada dato se mide en un instante algo distinto: las partes no pueden salirse del nivel.
        let scale = max(wholeMac, known)
        card.parts = main.map { Gauge(name: $0, percent: ($1 ?? 0) / scale * 100) }
    }
    card.live = main.map { Indicator(name: $0, value: text($1)) } + others.map { Indicator(name: $0, value: text($1), note: $2) }
    return card
}

private func describe(_ unit: SoCActivity.Unit) -> String {
    percent(unit.activePercent) + (unit.mhz.map { " · \(num($0)) MHz" } ?? "")
}

private func coreName(_ core: SoCActivity.Unit) -> String { core.name.replacingOccurrences(of: "CPU", with: "") }

private func processorGroup(_ activity: SoCActivity) -> IndicatorGroup {
    let kinds = [(activity.performanceCores, "Núcleos de rendimiento (P)"), (activity.efficiencyCores, "Núcleos de eficiencia (E)")]
    return IndicatorGroup(
        title: "CPU",
        indicators: kinds.map { cores, name in
            Indicator(name: name, value: activity.mean(cores).map(percent), note: "Uso medio.")
        } + activity.cores.map { core in
            Indicator(name: "Núcleo \(coreName(core))", value: describe(core))
        })
}

private func powerGroup(_ watts: [String: Double]) -> IndicatorGroup {
    /// Suma de los canales; nil si este chip no tiene ninguno.
    func total(_ channels: String...) -> Double? {
        let found = channels.compactMap { watts[$0] }
        return found.isEmpty ? nil : found.reduce(0, +)
    }
    func text(_ value: Double?) -> String? { value.map { num($0, 2) + " W" } }
    return IndicatorGroup(
        title: "Potencia",
        indicators: [
            Indicator(name: "Potencia de la CPU", value: text(total("CPU Energy"))),
            Indicator(name: "Potencia de la GPU", value: text(total("GPU Energy"))),
            Indicator(name: "Potencia del Neural Engine", value: text(total("ANE"))),
            Indicator(name: "Potencia de la memoria", value: text(total("DRAM"))),
            Indicator(name: "Controlador de memoria", value: text(total("AMCC", "DCS"))),
            Indicator(name: "Controlador de pantalla", value: text(total("DISP", "DISPEXT")),
                      note: "La parte del chip, no el panel."),
            Indicator(name: "Cámara (ISP)", value: text(total("ISP"))),
            Indicator(name: "Motor de vídeo", value: text(total("AVE", "VDEC", "MSR")), note: "Codificar, descodificar y escalar."),
        ])
}

private func gpuGroup(_ gpu: GPU?, _ stats: [String: Int64], _ activity: SoCActivity.Unit?) -> IndicatorGroup {
    let use = activity.map(describe)
    return IndicatorGroup(
        title: "GPU",
        indicators: [
            Indicator(name: "Uso", value: use),
            Indicator(name: "Memoria de la GPU en uso", value: stats["In use system memory"].map(megabytes)),
            Indicator(name: "Memoria de la GPU reservada", value: stats["Alloc system memory"].map(megabytes)),
            Indicator(name: "Reinicios de la GPU", value: stats["recoveryCount"].map(grouped), note: "Lo normal es 0."),
            Indicator(name: "Núcleos", value: gpu?.cores.map(grouped)),
            Indicator(name: "Metal 3", value: gpu?.metal3.map { $0 ? "Sí" : "No" }),
        ])
}

private func temperatureGroup(_ temperatures: Temperatures) -> IndicatorGroup {
    IndicatorGroup(
        title: "Temperatura",
        indicators: [
            Indicator(name: "Chip, máxima", value: celsius(temperatures.socDieMaxC)),
            Indicator(name: "Chip, media", value: celsius(temperatures.socDieMeanC),
                      note: "\(temperatures.socDieSensors) sensores."),
            Indicator(name: "Núcleos P", value: celsius(temperatures.pCoresMaxC)),
            Indicator(name: "GPU", value: celsius(temperatures.gpuMaxC)),
        ] + temperatures.sensors.enumerated().map { index, sensor in
            Indicator(name: "Sensor \(index + 1): \(sensor.name)", value: celsius(sensor.celsius))
        })
}

private func chipGroup(_ system: SystemInfo) -> IndicatorGroup {
    let extensions = ["AES", "SHA3", "BF16", "I8MM", "SME", "SME2"]
        .filter { (try? sysctlInt("hw.optional.arm.FEAT_\($0)")) == 1 }
    return IndicatorGroup(
        title: "Características",
        indicators: system.perfLevels.map { level in
            Indicator(name: level.name == "Performance" ? "Núcleos P" : level.name == "Efficiency" ? "Núcleos E" : level.name,
                      value: "\(level.cores)", note: "\(megabytes(level.l2CacheBytes)) de caché L2.")
        } + [Indicator(name: "Extensiones", value: extensions.isEmpty ? nil : extensions.joined(separator: ", "),
                       note: "Instrucciones de cifrado y de cálculo para IA.")])
}

// MARK: Memoria

private func memoryReading(detailed: Bool) -> LiveReading {
    var reading = LiveReading()
    guard let memory = reading.read("Memoria", readMemory), let use = reading.read("Memoria en uso", readMemoryUse),
          let total = reading.read("Memoria instalada", { try sysctlInt("hw.memsize") }) else { return reading }
    let pressure = ["normal": "Normal", "warning": "Alta", "critical": "Crítica"][memory.pressure] ?? memory.pressure
    var card = LiveCard(kind: .memory, gauge: Gauge(name: "En uso", percent: Double(use.used) / Double(total) * 100))
    card.parts = [("Apps", use.apps), ("Fija", use.wired), ("Comprimida", use.compressed)]
        .map { Gauge(name: $0, percent: Double($1) / Double(total) * 100) }
    card.live = [
        Indicator(name: "Presión", value: pressure, note: "Lo que de verdad indica si falta memoria."),
        Indicator(name: "Apps", value: gigabytes(Double(use.apps))),
        Indicator(name: "Fija", value: gigabytes(Double(use.wired)), note: "Del sistema; no se puede mover."),
        Indicator(name: "Comprimida", value: gigabytes(Double(use.compressed))),
        Indicator(name: "En uso", value: gigabytes(Double(use.used))),
        Indicator(name: "Libre", value: gigabytes(Double(total - use.used)), note: "Cuenta lo que macOS puede soltar al momento."),
        Indicator(name: "Caché", value: gigabytes(Double(use.cached)), note: "Archivos abiertos hace poco; se suelta al momento."),
        Indicator(name: "Intercambio", value: gigabytes(Double(memory.swapUsedBytes)), note: "Memoria pasada al SSD."),
    ]
    card.bar = BarValues(main: gigabytes(Double(use.used)), second: num(Double(total - use.used) / 1_073_741_824, 1) + " libre")
    reading.cards = [card]
    guard detailed else { return reading }
    func pages(_ count: UInt64) -> String { gigabytes(Double(count) * Double(memory.pageSizeBytes)) }
    reading.cards[0].groups = [
        IndicatorGroup(title: "Uso", indicators: [
            Indicator(name: "Presión", value: pressure, note: "Lo que de verdad indica si falta memoria."),
            Indicator(name: "Disponible según macOS", value: "\(memory.freePercent) %"),
            Indicator(name: "Activa", value: pages(memory.activePages)),
            Indicator(name: "Inactiva", value: pages(memory.inactivePages), note: "Se puede reutilizar."),
            Indicator(name: "Fija", value: pages(memory.wiredPages), note: "Del sistema; no se puede mover."),
            Indicator(name: "Comprimida", value: pages(memory.compressedPages)),
            Indicator(name: "Libre", value: pages(memory.freePages), note: "Que sea poca es normal."),
        ]),
        IndicatorGroup(title: "Intercambio con el SSD", indicators: [
            Indicator(name: "Intercambio en uso", value: gigabytes(Double(memory.swapUsedBytes))),
            Indicator(name: "Intercambio reservado", value: gigabytes(Double(memory.swapTotalBytes))),
            Indicator(name: "Páginas leídas del SSD", value: grouped(Int64(memory.swapins)), note: "Desde el arranque."),
            Indicator(name: "Páginas escritas en el SSD", value: grouped(Int64(memory.swapouts)), note: "Desde el arranque."),
        ]),
    ]
    return reading
}

// MARK: Batería

/// macOS renueva la corriente cada minuto, y recién enchufado o desenchufado aún es la de antes: si el SMC la da, es la de
/// ahora.
private final class BatteryReader: @unchecked Sendable {
    private let smc = Result { try SMC() }

    func read(detailed: Bool) -> LiveReading {
        var reading = LiveReading()
        guard var battery = reading.read("Batería", readBattery) else { return reading }
        let smc = reading.read("Corriente de la batería", smc.get)
        if let current = smc?.int16("B0AC") {
            battery.amperageMa = current
            battery.isCharging = battery.externalConnected == true && current > 50
        }
        // Sin signo: 65535, aquí −1, es que no está gastando.
        let minutes = smc?.int16("B0TE").flatMap { $0 > 0 ? $0 : nil }
        return batteryReading(battery, reading, minutesLeft: minutes, inputWatts: smc?.float("PDTR"), detailed: detailed)
    }
}

private func batteryReading(_ battery: Battery, _ started: LiveReading, minutesLeft: Int64?, inputWatts: Double?,
                            detailed: Bool) -> LiveReading {
    var reading = started
    let power = reading.read("Carga", readPower)
    let health = battery.rawMaxCapacityMah.flatMap { raw in
        battery.designCapacityMah > 0 ? raw * 100 / battery.designCapacityMah : nil
    }
    let capacity = health.map { "\($0) %" }
    let charge = power?.batteryPercent.map { "\($0) %" }
    let state = battery.isCharging == true ? "Cargando" : battery.externalConnected.map {
        !$0 ? "En uso" : (battery.amperageMa ?? 0) < 0 ? "Enchufado" : "Sin cargar"
    }
    let watts = battery.voltageMv.flatMap { mv in battery.amperageMa.map { num(Double(mv * $0) / 1e6, 1) + " W" } }
    let cells = battery.cellVoltagesMv ?? []
    var card = LiveCard(kind: .battery, gauge: power?.batteryPercent.map { Gauge(name: "Carga", percent: Double($0)) })
    let adapter = battery.externalConnected == false ? "Sin enchufar" : battery.adapterWatts.map { "\($0) W" }
    let input = battery.externalConnected == false ? "Sin enchufar" : inputWatts.map { num($0, 1) + " W" }
    let volts = battery.voltageMv.map { num(Double($0) / 1000, 2) + " V" }
    card.live = [
        Indicator(name: "Estado", value: state),
        Indicator(name: "Autonomía", value: batteryTimeLeft(minutes: minutesLeft), note: "Estimación del medidor de la batería."),
        Indicator(name: "Potencia", value: watts, note: "Negativa cuando se gasta."),
        Indicator(name: "Temperatura", value: celsius(battery.temperatureC)),
        Indicator(name: "Entrada", value: input, note: "Lo que llega ahora del cargador, para el Mac y la batería."),
        Indicator(name: "Cargador", value: adapter, note: "Lo máximo que da."),
    ]
    card.slow = [Indicator(name: "Salud", value: capacity), Indicator(name: "Ciclos", value: grouped(battery.cycleCount))]
    if let power, let percent = power.batteryPercent {
        card.bar = BarValues(main: "\(percent)", second: power.source == "bateria" ? "" : "⚡︎")
    }
    reading.cards = [card]
    guard detailed else { return reading }
    reading.cards[0].groups = [
        IndicatorGroup(title: "Salud", indicators: [
            Indicator(name: "Capacidad respecto a la de diseño", value: capacity, note: "Apple la da por gastada por debajo del 80 %."),
            Indicator(name: "Capacidad actual", value: battery.rawMaxCapacityMah.map { grouped($0) + " mAh" },
                      note: "De diseño: \(grouped(battery.designCapacityMah)) mAh."),
            Indicator(name: "Ciclos", value: grouped(battery.cycleCount),
                      note: battery.designCycleCount.map { "Diseñada para \(grouped($0))." }),
            Indicator(name: "Diferencia entre celdas",
                      value: cells.min().flatMap { low in cells.max().map { "\($0 - low) mV" } },
                      note: "Cuanto menor, más equilibradas."),
            Indicator(name: "Temperatura máxima registrada", value: battery.lifetimeMaxC.map { "\($0) °C" }),
            Indicator(name: "Temperatura mínima registrada", value: battery.lifetimeMinC.map { "\($0) °C" }),
        ]),
        IndicatorGroup(title: "Carga", indicators: [
            Indicator(name: "Carga", value: charge),
            Indicator(name: "Estado", value: state),
            Indicator(name: "Potencia de la batería", value: watts, note: "Negativa cuando se gasta."),
            Indicator(name: "Tensión", value: volts),
            Indicator(name: "Corriente", value: battery.amperageMa.map { "\(grouped($0)) mA" }, note: "Negativa cuando se gasta."),
            Indicator(name: "Temperatura", value: celsius(battery.temperatureC)),
            Indicator(name: "Cargador", value: adapter),
        ]),
    ]
    return reading
}

// MARK: SSD y sistema

/// Cada segundo, la temperatura, por el SMC, y la velocidad, entre dos lecturas seguidas; tras una pausa, se empieza de
/// nuevo. El espacio y el SMART, que apenas cambian, cada minuto.
private final class SSDReader: @unchecked Sendable {
    private let detailed: Bool
    private let smc = Result { try SMC() }
    private var interval = Interval<DiskBytes>()
    private var slow: (reading: LiveReading, at: TimeInterval)?

    init(detailed: Bool) { self.detailed = detailed }

    func read() -> LiveReading {
        let now = ProcessInfo.processInfo.systemUptime
        if slow.map({ now - $0.at >= 60 }) ?? true { slow = (ssdReading(detailed: detailed), now) }
        guard var reading = slow?.reading else { return LiveReading() }
        let temperature = reading.read("Temperatura del SSD", smc.get)?.float("TH0x")
        reading.cards[0].live.insert(Indicator(name: "Temperatura", value: celsius(temperature)), at: 0)
        guard let bytes = reading.read("Velocidad del SSD", readDiskBytes) else { return reading }
        let previous = interval.advance(to: bytes)
        func rate(_ total: KeyPath<DiskBytes, Int64>) -> String {
            previous.map { speed(Double(bytes[keyPath: total] - $0.from[keyPath: total]) / $0.seconds) } ?? "Midiendo…"
        }
        reading.cards[0].live += [Indicator(name: "Lectura", value: rate(\.read)), Indicator(name: "Escritura", value: rate(\.written))]
        return reading
    }
}

private func ssdReading(detailed: Bool) -> LiveReading {
    var reading = LiveReading()
    let space = reading.read("Espacio", readDiskSpace)
    var card = LiveCard(kind: .ssd, gauge: space.map {
        Gauge(name: "Ocupado", percent: Double($0.total - $0.free) / Double($0.total) * 100)
    })
    // GB de mil millones de bytes, como el Finder, pero sin contar lo que macOS podría purgar.
    card.live = [Indicator(name: "Libre", value: space.map { "\(grouped($0.free / 1_000_000_000)) GB" },
                           note: space.map { "De \(grouped($0.total / 1_000_000_000)) GB." })]
    reading.cards = [card]
    // El SMART lanza otro programa: solo si se va a enseñar.
    guard detailed else { return reading }
    let ssd = reading.read("SMART", readSSD)
    reading.cards[0].slow = [
        Indicator(name: "Vida restante", value: ssd?.health["percentage_used"].map { "\(max(0, 100 - $0)) %" }),
        Indicator(name: "Errores de datos", value: ssd?.health["media_errors"].map(grouped)),
        Indicator(name: "Datos escritos", value: ssd?.health["data_units_written"].map(terabytes)),
        Indicator(name: "Datos leídos", value: ssd?.health["data_units_read"].map(terabytes)),
    ]
    reading.cards[0].groups = ssd.map { [$0.healthGroup, $0.usageGroup] } ?? []
    return reading
}

private func readDiskSpace() throws -> (total: Int64, free: Int64) {
    let values = try URL(fileURLWithPath: "/System/Volumes/Data")
        .resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
    guard let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity, total > 0 else {
        throw ProbeError("macOS no da el espacio del disco")
    }
    return (Int64(total), Int64(free))
}

private final class NetworkReader: @unchecked Sendable {
    private var interval = Interval<[String: NetworkBytes]>()

    func read() -> LiveReading {
        var reading = LiveReading()
        guard let bytes = reading.read("Red", readNetworkBytes) else { return reading }
        let previous = interval.advance(to: bytes)
        func rate(_ total: KeyPath<NetworkBytes, UInt32>) -> String {
            previous.map { previous in
                // `&-`: la resta sale bien aunque el contador haya vuelto a cero entre medias.
                let moved = bytes.compactMap { name, now in previous.from[name].map { now[keyPath: total] &- $0[keyPath: total] } }
                return speed(moved.map(Double.init).reduce(0, +) / previous.seconds, decimals: 2)
            } ?? "Midiendo…"
        }
        reading.cards = [LiveCard(kind: .network, live: [Indicator(name: "Bajada", value: rate(\.received)),
                                                         Indicator(name: "Subida", value: rate(\.sent))])]
        return reading
    }
}

@Sendable private func systemReading() -> LiveReading {
    var reading = LiveReading()
    guard let system = reading.read("Sistema", readSystem) else { return reading }
    let hours = system.uptimeSeconds / 3600
    let thermal = ["nominal": "Normal", "fair": "Templado", "serious": "Caliente", "critical": "Crítico"]
    let power = reading.read("Energía", readPower)
    reading.cards = [LiveCard(kind: .system, slow: [
        Indicator(name: "Modelo", value: system.model),
        Indicator(name: "macOS", value: "\(system.macosVersion) (\(system.macosBuild))"),
        Indicator(name: "Desde el arranque", value: "\(hours / 24) d \(hours % 24) h"),
        Indicator(name: "Estado térmico", value: power.map { thermal[$0.thermalState] ?? $0.thermalState }),
        Indicator(name: "Modo de bajo consumo", value: power.map { $0.lowPowerMode ? "Sí" : "No" }),
    ])]
    return reading
}
