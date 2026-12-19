import Foundation

// Prueba de estrés (fase 3). Primero carga cada bloque por separado (núcleos E, núcleos P, GPU) con una
// pausa detrás, para ver qué sensor de temperatura responde a cada uno; después todo a la vez hasta el
// estado estable, y al final un enfriamiento vigilado.
// Solo arranca con corriente, estado térmico nominal y batería al 50 % o más. La carga se aborta en
// `serious`, con presión térmica `Trapping` o `Sleeping` (powermetrics), con algún sensor del die a 100 °C o un núcleo a 115 °C,
// al desconectar el cargador, con la batería por debajo del 50 %, ante un error de cálculo o con Ctrl-C;
// tras un aborto se salta al enfriamiento, salvo si lo ha cancelado alguien. En el MacBook Air M4 `thermalState` siguió en nominal a 85 °C y
// con presión Heavy: por eso los dos criterios de powermetrics y temperatura.

/// Niveles de powermetrics por encima de Heavy (Heavy se alcanza en cualquier carga sostenida).
private let abortPressures: Set<String> = ["Trapping", "Sleeping"]
/// Segundos con carga sin presión térmica de powermetrics que se toleran.
private let maxBlindSeconds = 10.0

struct Step {
    let name: String
    let seconds: Int
    let loads: Set<LoadKind>
}

func stressPlan(fullLoadSeconds: Int) -> [Step] {
    [Step(name: "reposo", seconds: 30, loads: []),
     Step(name: "nucleos_e", seconds: 45, loads: [.eCores]), Step(name: "pausa_e", seconds: 45, loads: []),
     Step(name: "nucleos_p", seconds: 45, loads: [.pCores]), Step(name: "pausa_p", seconds: 45, loads: []),
     Step(name: "gpu", seconds: 45, loads: [.gpu]), Step(name: "pausa_gpu", seconds: 45, loads: []),
     Step(name: "todo", seconds: fullLoadSeconds, loads: Set(LoadKind.stress)),
     Step(name: "enfriamiento", seconds: 90, loads: [])]
}

struct StepResult: Codable {
    let name: String
    let loads: [LoadKind]
    let plannedSeconds: Int
    let seconds: Double
    let workers: [WorkerResult]
    let power: [PowerSample]
    let powermetricsErrors: [String]
    /// Claves que powermetrics no dio en este paso: un cambio de formato de macOS.
    let powermetricsMissingKeys: [String]
}

struct StepSummary: Codable {
    let name: String
    let seconds: Double
    /// Medias de la segunda mitad del paso, cuando la temperatura ya se ha asentado algo.
    let cpuW: Double?
    let gpuW: Double?
    let combinedW: Double?
    let clusterActivePercent: [String: Double]
    /// Lo mismo en los primeros 20 s: con carga larga macOS baja los núcleos P al calentarse y acaba parándolos. nil
    /// en los archivos anteriores al campo.
    let combinedWStart: Double?
    let clusterActivePercentStart: [String: Double]?
    let socDieMaxC: Double?
    let thermalPressures: [String]
    /// Bloques por segundo (CPU, suma de hilos) o despachos por segundo (GPU).
    var unitsPerSecond: [String: Double]
    let mismatches: Int
}

struct StressTest: TestResult {
    var schemaVersion = 1
    let startedAt: Date
    let system: SystemInfo
    let lowPowerMode: Bool
    let abortCause: AbortCause?
    let abortReason: String?
    let problems: [String]
    let gpuIterations: UInt32
    let gpuRecoveryCountBefore: Int64
    /// nil si no se pudo leer (-1 en los archivos anteriores).
    let gpuRecoveryCountAfter: Int64?
    let summary: [StepSummary]
    /// °C que sube cada sensor al final de cada paso con carga respecto al final del último reposo anterior
    /// (medias de los últimos 10 s).
    let sensorRise: [String: [String: Double]]
    let steps: [StepResult]
    let ticks: [Tick]

    /// El resumen con los despachos de la GPU llevados a un mismo tamaño: cada prueba calibra el suyo.
    var comparableSummary: [StepSummary] {
        summary.map { step in
            var step = step
            step.unitsPerSecond[LoadKind.gpu.rawValue]? *= Double(gpuIterations) / 65_536
            return step
        }
    }
}

private func mean(_ values: [Double]) -> Double? {
    values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
}

private func activity(_ samples: some Sequence<PowerSample>) -> [String: Double] {
    var active: [String: [Double]] = [:]
    for cluster in samples.flatMap(\.clusters) {
        active[cluster.name ?? "?", default: []] += cluster.cores.compactMap(\.activePercent)
    }
    return active.compactMapValues(mean)
}

private func summarize(_ step: StepResult, ticks: [Tick]) -> StepSummary {
    let settled = step.power.suffix(max(1, step.power.count / 2))
    let first = step.power.prefix(20)
    var units: [String: Double] = [:]
    for load in Set(step.workers.map(\.load)) {
        let workers = step.workers.filter { $0.load == load }
        units[load.rawValue] = Double(workers.map(\.units).reduce(0, +)) / max(workers.map(\.seconds).max()!, 0.001)
    }
    var pressures: [String] = []
    for pressure in step.power.compactMap(\.thermalPressure) where !pressures.contains(pressure) {
        pressures.append(pressure)
    }
    return StepSummary(name: step.name, seconds: step.seconds,
                       cpuW: mean(settled.compactMap(\.cpuMw)).map { $0 / 1000 },
                       gpuW: mean(settled.compactMap(\.gpuMw)).map { $0 / 1000 },
                       combinedW: mean(settled.compactMap(\.combinedMw)).map { $0 / 1000 },
                       clusterActivePercent: activity(settled),
                       combinedWStart: mean(first.compactMap(\.combinedMw)).map { $0 / 1000 },
                       clusterActivePercentStart: activity(first),
                       socDieMaxC: ticks.filter { $0.step == step.name }.compactMap(\.socDieMaxC).max(),
                       thermalPressures: pressures,
                       unitsPerSecond: units,
                       mismatches: step.workers.map(\.mismatches).reduce(0, +))
}

/// Media de cada sensor en los últimos 10 s de un paso.
private func tailMeans(_ step: String, ticks: [Tick]) -> [String: Double] {
    let own = ticks.filter { $0.step == step }
    guard let end = own.last?.t else { return [:] }
    var values: [String: [Double]] = [:]
    for tick in own where tick.t >= end - 10 {
        for (sensor, celsius) in tick.temperatures ?? [:] { values[sensor, default: []].append(celsius) }
    }
    return values.compactMapValues(mean)
}

private func sensorRise(_ steps: [StepResult], ticks: [Tick]) -> [String: [String: Double]] {
    var rise: [String: [String: Double]] = [:]
    var baseline: [String: Double] = [:]
    for step in steps {
        let tail = tailMeans(step.name, ticks: ticks)
        guard !step.loads.isEmpty else {
            baseline = tail
            continue
        }
        for (sensor, celsius) in tail {
            guard let base = baseline[sensor] else { continue }
            rise[sensor, default: [:]][step.name] = ((celsius - base) * 10).rounded() / 10
        }
    }
    return rise
}

/// `recoveryCount` de la GPU: cuenta sus reinicios. Sin él no se puede decir que la GPU aguantó.
private func gpuRecoveryCount() throws -> Int64 {
    guard let count = try readGPU().performanceStatistics["recoveryCount"] else {
        throw ProbeError("IOAccelerator sin recoveryCount")
    }
    return count
}

// MARK: Prueba

func stressTest(_ session: TestSession, fullLoadSeconds: Int, admin: Bool) throws -> ExitCode {
    if !admin {
        // El ticket de «sudo -v» solo era para powermetrics.
        session.onExit {
            (try? run(["/usr/bin/sudo", "-k"], timeout: 5))?.status == 0
                ? nil : "no se pudo invalidar el ticket de sudo: ejecuta «sudo -k»"
        }
    }
    let plan = stressPlan(fullLoadSeconds: fullLoadSeconds)
    let total = plan.map(\.seconds).reduce(0, +)
    guard session.confirm(duration: fullLoadSeconds) else { return .cancelled }
    print("Calculando las referencias…")
    let gpu = try GPULoad()
    let loads: [VerifiedLoad] = try cpuLoads(session.system) + [gpu]
    let recoveryBefore = try gpuRecoveryCount()
    // Sin powermetrics no se sabe la potencia ni la presión térmica: no se carga nada.
    let file = session.context.baseDir.appendingPathComponent("resultados/.macdiag-powermetrics.tmp")
    let stream = try PowerMetricsStream(seconds: total + 10, file: file, admin: admin, session: session)

    session.begin()
    var results: [StepResult] = []
    for (index, step) in plan.enumerated() {
        // Tras un aborto solo queda enfriar; si la ha cancelado alguien, ni eso.
        if let reason = session.abort.reason, index < plan.count - 1 || reason.cause == .cancelled { continue }
        print("  \(stepMark)\(stepLabel(step.name)) (\(clock(step.seconds)))")
        results.append(runStep(step, isCooling: index == plan.count - 1, loads: loads, stream: stream, session: session))
    }
    let ticks = session.end()

    session.problems += results.flatMap(powerProblems)
    var recoveryAfter: Int64?
    do {
        let count = try gpuRecoveryCount()
        recoveryAfter = count
        if count != recoveryBefore {
            session.problems.append("la GPU se ha reiniciado: recoveryCount de \(recoveryBefore) a \(count)")
        }
    } catch {
        session.problems.append("no se pudo leer recoveryCount al acabar: \(describe(error))")
    }

    let summary = results.map { summarize($0, ticks: ticks) }
    let rise = sensorRise(results, ticks: ticks)
    printSummary(summary)
    printHotSensors(rise)
    let test = StressTest(startedAt: session.startedAt, system: session.system, lowPowerMode: session.power.lowPowerMode,
                          abortCause: session.abort.reason?.cause, abortReason: session.redactedAbort,
                          problems: session.redactedProblems, gpuIterations: gpu.iterations,
                          gpuRecoveryCountBefore: recoveryBefore, gpuRecoveryCountAfter: recoveryAfter,
                          summary: summary, sensorRise: rise, steps: results, ticks: ticks)
    return session.finish(test, failures: [])
}

/// Un paso: carga hasta el plazo y lee powermetrics cada segundo. Un aborto lo corta, salvo el enfriamiento.
private func runStep(_ step: Step, isCooling: Bool, loads: [VerifiedLoad], stream: PowerMetricsStream,
                     session: TestSession) -> StepResult {
    let abort = session.abort
    session.step = step.name
    let start = Date()
    let deadline = start.addingTimeInterval(Double(step.seconds))
    let load = LoadRun(loads.filter { step.loads.contains($0.kind) }, until: deadline, abort: abort)
    var samples: [PowerSample] = []
    var errors: [String] = []
    var lastPressure = start
    while Date() < deadline, abort.reason == nil || (isCooling && abort.reason?.cause != .cancelled) {
        Thread.sleep(forTimeInterval: min(1, max(0, deadline.timeIntervalSinceNow)))
        do {
            let new = try stream.newSamples()
            samples += new.samples
            errors += new.errors
            let pressures = new.samples.compactMap(\.thermalPressure)
            if !pressures.isEmpty { lastPressure = Date() }
            if let pressure = pressures.first(where: abortPressures.contains) {
                abort.set(.thermal, "presión térmica \(pressure)")
            }
        } catch {
            errors.append(describe(error))
        }
        if !step.loads.isEmpty, Date().timeIntervalSince(lastPressure) > maxBlindSeconds {
            abort.set(.blind, "powermetrics lleva más de \(num(maxBlindSeconds)) s sin dar la presión térmica")
        }
    }
    return StepResult(name: step.name, loads: LoadKind.allCases.filter(step.loads.contains),
                      plannedSeconds: step.seconds, seconds: Date().timeIntervalSince(start),
                      workers: load.join(), power: samples, powermetricsErrors: errors,
                      powermetricsMissingKeys: stream.missingKeys)
}

private func powerProblems(_ step: StepResult) -> [String] {
    var problems = step.workers.flatMap(\.errors).map { "\(step.name): \($0)" }
    // Una muestra por segundo, algo menos con carga.
    if !step.powermetricsErrors.isEmpty || Double(step.power.count) < 0.8 * (step.seconds - 3) {
        problems.append("\(step.name): \(step.powermetricsErrors.count) fallos de powermetrics, "
                        + "\(step.power.count) muestras en \(num(step.seconds)) s"
                        + (step.powermetricsErrors.first.map { " (\($0))" } ?? ""))
    }
    if !step.powermetricsMissingKeys.isEmpty {
        problems.append("\(step.name): powermetrics no dio \(step.powermetricsMissingKeys.joined(separator: ", "))")
    }
    return problems
}

// MARK: Salida

private func printSummary(_ summary: [StepSummary]) {
    printTable("Potencia y temperatura (medias de la segunda mitad de cada paso)",
               header: ["Paso", "Duración", "CPU W", "GPU W", "Total W", "Máx. °C", "Errores"],
               summary.map { [stepLabel($0.name), clock(Int($0.seconds.rounded())), num($0.cpuW, 1), num($0.gpuW, 1),
                              num($0.combinedW, 1), num($0.socDieMaxC, 1), String($0.mismatches)] })
    let clusters = Set(summary.flatMap(\.clusterActivePercent.keys)).sorted()
    printTable("Actividad de los núcleos y presión térmica",
               header: ["Paso", "Total W al empezar"] + clusters.map { "\($0) %" } + ["P % al empezar", "Presión"],
               summary.map { row in
                   [stepLabel(row.name), num(row.combinedWStart, 1)] + clusters.map { num(row.clusterActivePercent[$0]) }
                       + [num(row.clusterActivePercentStart?.first { $0.key.hasPrefix("P") }?.value),
                          row.thermalPressures.joined(separator: " → ")]
               })
}

/// Cada bloque calienta todo el die: lo que lo delata es qué sensores suben más que la media de su grupo (PMU, PMU2)
/// en ese paso. Se listan los que la superan en un 15 % o más.
private func printHotSensors(_ rise: [String: [String: Double]]) {
    var rows: [(name: String, value: String)] = []
    for block in LoadKind.stress.map(\.rawValue) {
        let rises = rise.filter { $0.key.contains("tdie") }.compactMap { sensor, steps in
            steps[block].map { (sensor: sensor, celsius: $0) }
        }
        guard let overall = mean(rises.map(\.celsius)) else {
            rows.append((stepLabel(block), "sin datos"))
            continue
        }
        var hot: [(sensor: String, ratio: Double)] = []
        for (_, group) in Dictionary(grouping: rises, by: { $0.sensor.split(separator: " ")[0] }) {
            guard let groupMean = mean(group.map(\.celsius)), groupMean > 0 else { continue }
            hot += group.map { ($0.sensor, $0.celsius / groupMean) }.filter { $0.ratio >= 1.15 }
        }
        let list = hot.sorted { $0.ratio > $1.ratio }.map { "\($0.sensor) ×\(num($0.ratio, 2))" }
        rows.append((stepLabel(block), "+\(num(overall, 1)) °C de media"))
        rows += (list.isEmpty ? ["ninguno destaca"] : list).map { ("", $0) }
    }
    printSection("Sensores que más suben con cada bloque (veces la media de su grupo)", rows)
}
