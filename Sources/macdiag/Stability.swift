import Foundation

// Estabilidad prolongada (fase 3). Busca fallos intermitentes, los que salen tras mucho rato o al cambiar de
// carga, no la disipación máxima (eso es la prueba de estrés): repite un ciclo que pasa por CPU, GPU, ANE y
// memoria por separado, con pausas entre medias, y termina con todo a la vez. Los saltos de reposo a carga son
// donde suelen fallar la alimentación y los relojes del SoC. Cada resultado se compara con su referencia.
// Guarda el resultado tras cada paso: si el Mac se cuelga o se reinicia, queda una prueba sin terminar que el
// informe señala. Al acabar busca informes de fallo nuevos y mensajes sin clasificar en el registro.
// La memoria ocupa una cuarta parte de la libre durante toda la prueba. No necesita sudo.

let stabilityCycle: [Step] = [
    Step(name: "reposo", seconds: 20, loads: []),
    Step(name: "cpu", seconds: 60, loads: [.eCores, .pCores]), Step(name: "pausa_cpu", seconds: 10, loads: []),
    Step(name: "gpu", seconds: 60, loads: [.gpu]), Step(name: "pausa_gpu", seconds: 10, loads: []),
    Step(name: "ane", seconds: 60, loads: [.ane]), Step(name: "pausa_ane", seconds: 10, loads: []),
    Step(name: "memoria", seconds: 60, loads: [.memory]), Step(name: "pausa_memoria", seconds: 10, loads: []),
    Step(name: "todo", seconds: 90, loads: Set(LoadKind.allCases)),
]

struct StabilityStep: Codable {
    let cycle: Int
    let name: String
    let loads: [LoadKind]
    /// false si lo cortó el final de la prueba o un aborto; nil en los archivos anteriores al campo.
    let complete: Bool?
    let seconds: Double
    let mismatches: Int
    let workers: [WorkerResult]
}

struct StabilityTest: TestResult {
    var schemaVersion = 1
    let startedAt: Date
    let system: SystemInfo
    let plannedMinutes: Int
    let seconds: Double
    /// false mientras corre: si se queda así, el proceso murió antes de acabar (cuelgue, reinicio o cierre).
    let finished: Bool
    /// Ciclos completos.
    let cycles: Int
    let mismatches: Int
    let memoryTestedBytes: Int
    let aneCpuRelativeRmsError: Double
    let aneLayerDevices: [String: Int]?
    /// Informes de panic, cuelgue o apagado con fecha posterior al inicio (solo al acabar).
    let newReports: [String]
    /// Grupos sin clasificar del registro en las últimas horas (solo al acabar).
    let unclassifiedLog: [String]
    let abortCause: AbortCause?
    let abortReason: String?
    let problems: [String]
    let steps: [StabilityStep]
    /// Sin el detalle de cada sensor: la prueba se guarda tras cada paso y puede durar dos horas.
    let ticks: [Tick]
}

func stabilityTest(_ session: TestSession, minutes: Int) throws -> ExitCode {
    guard session.confirm(duration: minutes) else { return .cancelled }

    print("Preparando las cargas…")
    let ane = try ANELoad(session)
    let memoryLoad = try MemoryLoad(fractionOfFree: 0.25, memory: session.memory)
    let loads: [VerifiedLoad] = try cpuLoads(session.system) + [try GPULoad(), ane, memoryLoad]
    session.problems += aneProblems(ane)

    session.begin(keepSensors: false)
    let startedAt = session.startedAt, abort = session.abort
    let end = startedAt.addingTimeInterval(Double(minutes * 60))
    var steps: [StabilityStep] = []
    var newReports: [String] = []
    var unclassifiedLog: [String] = []
    func result(finished: Bool, ticks: [Tick]) -> StabilityTest {
        StabilityTest(
            startedAt: startedAt, system: session.system, plannedMinutes: minutes,
            seconds: ticks.last?.t ?? 0, finished: finished,
            cycles: steps.filter { $0.name == stabilityCycle.last?.name && $0.complete == true }.count,
            mismatches: steps.map(\.mismatches).reduce(0, +), memoryTestedBytes: memoryLoad.bytes,
            aneCpuRelativeRmsError: ane.cpuRelativeError, aneLayerDevices: ane.layerDevices, newReports: newReports,
            unclassifiedLog: unclassifiedLog, abortCause: abort.reason?.cause, abortReason: session.redactedAbort,
            problems: session.redactedProblems, steps: steps, ticks: ticks)
    }

    print("  en marcha hasta las \(DateFormatter.localizedString(from: end, dateStyle: .none, timeStyle: .short))…")
    // Guardar ya, antes del primer paso: un cuelgue en él también deja rastro.
    try session.save(result(finished: false, ticks: []))
    var round = 1
    run: while true {
        for step in stabilityCycle {
            guard abort.reason == nil, Date() < end else { break run }
            session.step = "\(round)·\(step.name)"
            print("  \(stepMark)\(stepLabel(step.name)), ciclo \(round) (\(clock(step.seconds)))")
            let start = Date()
            let full = start.addingTimeInterval(Double(step.seconds))
            let deadline = min(full, end)
            let workers = LoadRun(loads.filter { step.loads.contains($0.kind) }, until: deadline, abort: abort).join()
            // Sin carga no hay hilos: el plazo se espera aquí, atento a un aborto.
            while Date() < deadline, abort.reason == nil { Thread.sleep(forTimeInterval: 0.25) }
            let mismatches = workers.map(\.mismatches).reduce(0, +)
            steps.append(StabilityStep(cycle: round, name: step.name, loads: LoadKind.allCases.filter(step.loads.contains),
                                       complete: Date() >= full, seconds: Date().timeIntervalSince(start),
                                       mismatches: mismatches, workers: workers))
            session.problems += workers.flatMap(\.errors).map { "ciclo \(round), \(step.name): \($0)" }
            let ticks = session.ticks
            let hottest = ticks.filter { $0.t >= start.timeIntervalSince(startedAt) }.compactMap(\.socDieMaxC).max()
            print("      \(mismatches) errores, máximo del chip \(num(hottest, 1)) °C")
            do { try session.save(result(finished: false, ticks: ticks)) } catch {
                abort.set(.conditions, "no se puede guardar el progreso: \(describe(error))")
            }
        }
        round += 1
    }
    let ticks = session.end()

    do {
        let evidence = try readEvidence(identity: session.context.identity,
                                        archiveDir: session.context.baseDir.appendingPathComponent("evidencia"))
        newReports = evidence.reports.filter { $0.modified >= startedAt }.map { "\($0.kind): \($0.name)" }
        session.problems += evidence.problems
    } catch {
        session.problems.append("no se pudieron buscar informes de fallo nuevos: \(describe(error))")
    }
    do {
        let hours = Int((Date().timeIntervalSince(startedAt) / 3600).rounded(.up))
        unclassifiedLog = try readLogSummary(identity: session.context.identity, hours: max(1, hours)).groups
            .filter { $0.knownNoise == nil && $0.last >= startedAt }
            .map { "\($0.process): \($0.message) (×\($0.count))" }
    } catch {
        session.problems.append("no se pudo leer el registro: \(describe(error))")
    }
    let test = result(finished: true, ticks: ticks)
    printSection("Resultado", [
        ("Pasos hechos", "\(steps.count)"), ("Ciclos completos", "\(test.cycles)"),
        ("Errores de cálculo", "\(test.mismatches)"),
        ("Fallos nuevos de macOS", newReports.isEmpty ? "ninguno" : newReports.joined(separator: ", ")),
        ("Mensajes desconocidos", "\(unclassifiedLog.count) en el registro"),
    ])
    return session.finish(test, failures: countedErrors(test.mismatches, "de cálculo")
                          + newReports.map { "Fallo nuevo de macOS: \($0)" })
}
