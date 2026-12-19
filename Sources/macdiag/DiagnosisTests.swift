import Foundation

// Reglas de diagnóstico sobre las pruebas activas de resultados/. Para cada una: qué errores encontró, si la carga
// falló o hubo que pararla por calor, y el rendimiento de la última completa frente a las anteriores comparables.

private extension TestResult {
    /// Los archivos sin causa son anteriores al campo: todos los abortados, cancelados a mano.
    var cause: AbortCause? { abortCause ?? (abortReason == nil ? nil : .cancelled) }
}

/// Errores de datos de una prueba: una ejecución con errores pide repetir; dos o más ya son
/// una repetición. `failing` lleva cada archivo con errores y su detalle. `checked`, solo los que acabaron y
/// verificaron algo: sin ninguno no se concluye nada.
private func addErrors(area: String, what: String, checked: [String], failing: [(file: String, detail: String)],
                       singleConfidence: Confidence, into c: inout Collected) {
    if checked.isEmpty, failing.isEmpty {
        c.unavailable.append("\(what): ninguna prueba llegó a comprobarlo")
        return
    }
    guard !failing.isEmpty else {
        c.findings.append(Finding(
            area: area, title: "\(what): ninguno", verdict: .noProblem,
            confidence: checked.count >= 2 ? .high : .medium,
            evidence: ["0 en \(checked.count) \(checked.count == 1 ? "prueba" : "pruebas")"],
            context: nil, recommendation: nil, sources: checked))
        return
    }
    let repeated = failing.count >= 2
    let total = Set(checked + failing.map(\.file)).count
    c.findings.append(Finding(
        area: area, title: "\(what) en \(failing.count) de \(total) pruebas",
        verdict: repeated ? .possibleFault : .attention, confidence: repeated ? .medium : singleConfidence,
        evidence: failing.map { "\(testDate($0.file)): \($0.detail)" },
        context: repeated ? nil : "Un fallo aislado no es concluyente: puede venir de la propia prueba.",
        recommendation: repeated
            ? "Ejecuta Apple Diagnostics y, si lo confirma, acude al servicio técnico."
            : "Repite la prueba; si vuelve a fallar, ejecuta Apple Diagnostics.",
        sources: failing.map(\.file)))
}

/// Un fallo de la carga (Metal, Core ML, E/S), una parada de seguridad o un aviso no son errores de cálculo, pero
/// tampoco una prueba sin problemas.
private func addInterruptions<T: TestResult>(area: String, _ runs: [Run<T>], into c: inout Collected) {
    func lines(_ cause: AbortCause) -> [(file: String, detail: String)] {
        runs.filter { $0.data.cause == cause }.map { ($0.file, $0.data.abortReason ?? cause.rawValue) }
    }
    let kinds: [(AbortCause, String, String, String)] = [
        (.loadFailure, "La carga falló", "Puede ser del equipo o del entorno (disco lleno, un fallo de macOS).",
         "Repite la prueba; si vuelve a fallar, ejecuta Apple Diagnostics."),
        (.thermal, "Prueba parada por temperatura",
         "Con carga sostenida es normal que macOS baje la frecuencia, pero no llegar a estos límites.",
         "Repite con el equipo frío, sobre una mesa y sin funda."),
        (.blind, "Prueba parada por perder la vigilancia", "No dice nada del equipo: se paró por precaución.",
         "Repite la prueba."),
    ]
    for (cause, title, context, recommendation) in kinds {
        let found = lines(cause)
        guard !found.isEmpty else { continue }
        c.findings.append(Finding(area: area, title: "\(title) (\(found.count))", verdict: .attention,
                                  confidence: .medium, evidence: found.map { "\(testDate($0.file)): \($0.detail)" },
                                  context: context, recommendation: recommendation, sources: found.map(\.file)))
    }
    // Los avisos de la última completa: lo que no pudo comprobar o no salió bien.
    if let last = runs.last(where: { $0.data.abortReason == nil }), !last.data.problems.isEmpty {
        c.findings.append(Finding(area: area, title: "La última prueba completa tuvo problemas", verdict: .attention,
                                  confidence: .low, evidence: last.data.problems, context: nil,
                                  recommendation: "Repite la prueba cuando estén resueltos.", sources: [last.file]))
    }
}

/// Si la ejecución más reciente no terminó, lo dice: las medidas son de la última completa.
private func abortNote<T: TestResult>(_ runs: [Run<T>]) -> [String] {
    guard let last = runs.last, let why = last.data.abortReason else { return [] }
    return ["la última prueba (\(testDate(last.file))) no terminó: \(why); las medidas son de la última completa"]
}

func stressFindings(_ runs: [Run<StressTest>], into c: inout Collected) {
    guard !runs.isEmpty else {
        c.unavailable.append("CPU y GPU con carga: no hay pruebas de estrés")
        return
    }
    for load in LoadKind.stress {
        let ran = runs.map { run in
            (file: run.file, complete: run.data.abortReason == nil,
             workers: run.data.steps.flatMap(\.workers).filter { $0.load == load })
        }
        let failing = ran.compactMap { run -> (file: String, detail: String)? in
            let mismatches = run.workers.map(\.mismatches).reduce(0, +)
            return mismatches > 0 ? (run.file, "\(mismatches) resultados distintos de la referencia") : nil
        }
        addErrors(area: "CPU y GPU", what: "Errores de cálculo en \(load.label)",
                  checked: ran.filter { $0.complete && $0.workers.contains { $0.units > 0 } }.map(\.file), failing: failing,
                  singleConfidence: .low, into: &c)
    }
    // El contador es -1 en los archivos anteriores que no pudieron leerlo.
    let recoveries = runs.compactMap { run -> (file: String, grown: Int64)? in
        guard let after = run.data.gpuRecoveryCountAfter, after >= 0 else { return nil }
        return (run.file, after - run.data.gpuRecoveryCountBefore)
    }
    addErrors(area: "CPU y GPU", what: "Reinicios de la GPU durante la carga", checked: recoveries.map(\.file),
              failing: recoveries.filter { $0.grown != 0 }.map { ($0.file, "recoveryCount cambió en \($0.grown)") },
              singleConfidence: .medium, into: &c)
    addInterruptions(area: "CPU y GPU", runs, into: &c)

    let complete = runs.filter { $0.data.abortReason == nil }
    guard let latest = complete.last else {
        c.unavailable.append("Rendimiento con carga: ninguna prueba de estrés terminó")
        return
    }
    let summary = latest.data.comparableSummary
    c.stressFile = latest.file
    c.stressSteps = summary
    // Cada paso se compara con los que duraron lo mismo: cuanto más largo, más baja la frecuencia por calor.
    let earlier = complete.dropLast().map(\.data).filter { $0.lowPowerMode == latest.data.lowPowerMode }
    func planned(_ test: StressTest, _ step: String) -> Int? { test.steps.first { $0.name == step }?.plannedSeconds }
    var lines: [String] = []
    var anomalous = false
    for step in summary {
        let comparable = earlier.filter { planned($0, step.name) == planned(latest.data, step.name) }
            .compactMap { $0.comparableSummary.first { $0.name == step.name } }
        for (load, rate) in step.unitsPerSecond.sorted(by: { $0.key < $1.key }) {
            let label = LoadKind(rawValue: load)?.label ?? load
            let result = compare(step.name == load ? label : "\(label) en el paso «\(step.name)»", unit: "unidades/s",
                                 latest: rate, previous: comparable.compactMap { $0.unitsPerSecond[load] },
                                 higherIsBetter: true, worseBy: performanceWorseBy)
            lines.append(result.line)
            anomalous = anomalous || result.anomalous
        }
    }
    guard !lines.isEmpty else {
        c.unavailable.append("Rendimiento con carga: la prueba del \(testDate(latest.file)) no tiene unidades por segundo")
        return
    }
    if let all = summary.first(where: { $0.name == "todo" }) {
        lines.append("todo a la vez: \(num(all.combinedW, 1)) W, die hasta \(num(all.socDieMaxC)) °C, "
                     + "presión \(all.thermalPressures.joined(separator: " → "))")
    }
    c.findings.append(Finding(
        area: "CPU y GPU",
        title: anomalous ? "Rendimiento sostenido por debajo de su línea base" : "Rendimiento sostenido con carga",
        verdict: anomalous ? .attention : .noProblem, confidence: earlier.count >= 2 ? .medium : .low,
        evidence: abortNote(runs) + lines,
        context: "Depende de la temperatura ambiente, de la superficie y de lo que hubiera abierto.",
        recommendation: anomalous
            ? "Repite con el equipo frío, sobre una mesa y con corriente; si se mantiene, puede disipar peor que antes."
            : nil,
        sources: [latest.file]))
}

func memoryFindings(_ runs: [Run<MemoryTest>], into c: inout Collected) {
    guard !runs.isEmpty else {
        c.unavailable.append("Memoria: no hay pruebas de memoria")
        return
    }
    let failing = runs.filter { $0.data.errorCount > 0 }
        .map { ($0.file, "\($0.data.errorCount) palabras distintas de las escritas") }
    addErrors(area: "Memoria", what: "Errores de memoria",
              checked: runs.filter { $0.data.abortReason == nil && $0.data.workers.contains { $0.passes > 0 } }.map(\.file), failing: failing,
              singleConfidence: .low, into: &c)
    addInterruptions(area: "Memoria", runs, into: &c)
    let complete = runs.filter { $0.data.abortReason == nil }
    guard let latest = complete.last else {
        c.unavailable.append("Ancho de banda de memoria: ninguna prueba de memoria terminó")
        return
    }
    let previous = complete.dropLast().map(\.data).filter { $0.plannedSeconds == latest.data.plannedSeconds }
    let result = compare("escritura más lectura", unit: "GB/s", latest: latest.data.throughputGBps,
                         previous: previous.map(\.throughputGBps), higherIsBetter: true, worseBy: performanceWorseBy)
    let pressures = "presión de memoria: \(latest.data.pressures.joined(separator: " → "))"
    c.findings.append(Finding(
        area: "Memoria",
        title: result.anomalous ? "Ancho de banda por debajo de su línea base" : "Ancho de banda de memoria",
        verdict: result.anomalous ? .attention : .noProblem, confidence: .low,
        evidence: abortNote(runs) + [result.line, pressures],
        context: "Baja si hay otras apps usando la memoria o si la presión pasó de normal.",
        recommendation: result.anomalous ? "Repite con las apps cerradas." : nil,
        sources: [latest.file]))
}

func ssdTestFindings(_ runs: [Run<SSDTest>], into c: inout Collected) {
    guard !runs.isEmpty else {
        c.unavailable.append("Velocidad del SSD: no hay pruebas del SSD")
        return
    }
    let failing = runs.filter { $0.data.verificationErrors > 0 }
        .map { ($0.file, "\($0.data.verificationErrors) palabras de 8 bytes distintas de las escritas") }
    addErrors(area: "SSD", what: "Errores de datos al releer el archivo de prueba",
              checked: runs.filter { $0.data.abortReason == nil && $0.data.sequentialReadMBps != nil }.map(\.file), failing: failing,
              singleConfidence: .low, into: &c)
    // Solo las pruebas con el registro de errores leído antes y después.
    let logCounts = runs.compactMap { run -> (file: String, before: Int64, after: Int64)? in
        guard let before = run.data.smartBefore.data?.health["num_err_log_entries"],
              let after = run.data.smartAfter.data?.health["num_err_log_entries"] else { return nil }
        return (run.file, before, after)
    }
    addErrors(area: "SSD", what: "Errores nuevos del SSD durante la prueba", checked: logCounts.map(\.file),
              failing: logCounts.filter { $0.after > $0.before }
                  .map { ($0.file, "el registro de errores del SSD pasó de \($0.before) a \($0.after)") },
              singleConfidence: .low, into: &c)
    addInterruptions(area: "SSD", runs, into: &c)

    let complete = runs.filter { $0.data.abortReason == nil }
    guard let latest = complete.last else {
        c.unavailable.append("Velocidad del SSD: ninguna prueba del SSD terminó")
        return
    }
    let earlier = complete.dropLast().map(\.data)
    let measures: [(String, String, KeyPath<SSDTest, Double?>, Bool)] = [
        ("escritura secuencial", "MB/s", \.sequentialWriteMBps, true),
        ("lectura secuencial", "MB/s", \.sequentialReadMBps, true),
        ("lectura al azar de 4 KiB, mediana", "µs", \.randomReadMedianUs, false),
    ]
    var results: [(line: String, anomalous: Bool)] = []
    for (name, unit, path, higherIsBetter) in measures {
        guard let value = latest.data[keyPath: path] else {
            c.unavailable.append("SSD, \(name): la prueba del \(testDate(latest.file)) no la tiene")
            continue
        }
        results.append(compare(name, unit: unit, latest: value, previous: earlier.compactMap { $0[keyPath: path] },
                               higherIsBetter: higherIsBetter, worseBy: performanceWorseBy))
    }
    guard !results.isEmpty else { return }
    let anomalous = results.contains { $0.anomalous }
    c.findings.append(Finding(
        area: "SSD", title: anomalous ? "Velocidad por debajo de su línea base" : "Velocidad del SSD",
        verdict: anomalous ? .attention : .noProblem, confidence: .low,
        evidence: abortNote(runs) + results.map(\.line),
        context: "La primera escritura tras mucho tiempo suele ser más lenta, y el espacio libre también influye.",
        recommendation: anomalous ? "Repite la prueba con más espacio libre." : nil,
        sources: [latest.file]))
}

func aneFindings(_ runs: [Run<ANETest>], into c: inout Collected) {
    guard !runs.isEmpty else {
        c.unavailable.append("Neural Engine: no hay pruebas del Neural Engine")
        return
    }
    let failing = runs.compactMap { run -> (file: String, detail: String)? in
        let r = run.data
        var details: [String] = []
        if r.mismatches > 0 { details.append("\(r.mismatches) inferencias distintas de su propia referencia") }
        if r.cpuRelativeRmsError > r.cpuTolerance {
            details.append("error frente a la CPU \(num(r.cpuRelativeRmsError, 3)) (tolerancia \(num(r.cpuTolerance, 1)))")
        }
        return details.isEmpty ? nil : (run.file, details.joined(separator: "; "))
    }
    addErrors(area: "Neural Engine", what: "Errores de cálculo en el Neural Engine",
              checked: runs.filter { $0.data.abortReason == nil && $0.data.inferences > 0 }.map(\.file), failing: failing,
              singleConfidence: .medium, into: &c)
    addInterruptions(area: "Neural Engine", runs, into: &c)
    let complete = runs.filter { $0.data.abortReason == nil }
    guard let latest = complete.last else {
        c.unavailable.append("Rendimiento del Neural Engine: ninguna prueba del Neural Engine terminó")
        return
    }
    let previous = complete.dropLast().map(\.data).filter { $0.plannedSeconds == latest.data.plannedSeconds }
    let result = compare("inferencias", unit: "por segundo", latest: latest.data.inferencesPerSecond,
                         previous: previous.map(\.inferencesPerSecond), higherIsBetter: true,
                         worseBy: performanceWorseBy)
    let unused = latest.data.layerDevices.map { $0["ane", default: 0] == 0 } ?? false
    let attention = result.anomalous || unused
    if latest.data.layerDevices == nil {
        c.unavailable.append("Dónde corrió el modelo del Neural Engine: \(latest.data.layerDevicesError ?? "sin motivo")")
    }
    let placement = latest.data.layerDevices.map { devices in
        "capas por dispositivo (MLComputePlan): "
            + devices.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    } ?? "no se sabe dónde colocó Core ML cada capa: \(latest.data.layerDevicesError ?? "sin motivo")"
    c.findings.append(Finding(
        area: "Neural Engine",
        title: unused ? "Core ML no usó el Neural Engine"
            : result.anomalous ? "Rendimiento del Neural Engine por debajo de su línea base" : "Rendimiento del Neural Engine",
        verdict: attention ? .attention : .noProblem, confidence: .low,
        evidence: abortNote(runs) + [result.line, placement],
        context: "Core ML decide dónde corre el modelo: si deja de usar el Neural Engine (p. ej., tras actualizar macOS), "
            + "el rendimiento cae sin que el Neural Engine falle.",
        recommendation: attention ? "Repite con las apps cerradas y mira las capas por dispositivo." : nil,
        sources: [latest.file]))
}

func stabilityFindings(_ runs: [Run<StabilityTest>], into c: inout Collected) {
    guard !runs.isEmpty else {
        c.unavailable.append("Estabilidad prolongada: no hay pruebas")
        return
    }
    let failing = runs.filter { $0.data.mismatches > 0 }
        .map { ($0.file, "\($0.data.mismatches) resultados distintos de la referencia") }
    let worked = runs.filter { $0.data.abortReason == nil && $0.data.steps.contains { $0.workers.contains { $0.units > 0 } } }
    addErrors(area: "Estabilidad", what: "Errores de cálculo en la estabilidad prolongada",
              checked: worked.map(\.file), failing: failing, singleConfidence: .medium, into: &c)
    addInterruptions(area: "Estabilidad", runs, into: &c)
    // Sin el guardado final, el proceso murió: cuelgue, reinicio, o la prueba se cerró a la fuerza.
    var issues = runs.filter { !$0.data.finished }.map {
        "\(testDate($0.file)): no terminó; lo último guardado es de los \(num($0.data.seconds / 60)) min"
    }
    issues += runs.filter { !$0.data.newReports.isEmpty }.map {
        "\(testDate($0.file)): informes de fallo nuevos: \($0.data.newReports.joined(separator: ", "))"
    }
    func line(_ run: Run<StabilityTest>) -> String {
        "\(testDate(run.file)): \(num(run.data.seconds / 60)) de \(run.data.plannedMinutes) min, \(run.data.cycles) ciclos "
            + "completos, \(run.data.unclassifiedLog.count) mensajes sin clasificar en el registro"
            + (run.data.abortReason.map { "; no terminó: \($0)" } ?? "")
    }
    let complete = runs.last { $0.data.finished && $0.data.abortReason == nil }
    if issues.isEmpty, complete == nil {
        c.unavailable.append("Cuelgues en la estabilidad prolongada: ninguna prueba terminó")
        return
    }
    c.findings.append(Finding(
        area: "Estabilidad",
        title: issues.isEmpty ? "Sin cuelgues ni informes de fallo" : "Interrupciones o informes de fallo",
        verdict: issues.isEmpty ? .noProblem : .attention, confidence: .low,
        evidence: issues + [complete, runs.last].compactMap { $0 }.reduce(into: []) { lines, run in
            if !lines.contains(line(run)) { lines.append(line(run)) }
        },
        context: "Una prueba cerrada a la fuerza con «Salir sin guardar» también queda sin terminar.",
        recommendation: issues.isEmpty
            ? nil : "Mira los panics y apagados del informe (leyendo los informes de fallo) y repite la prueba.",
        sources: runs.map(\.file)))
}
