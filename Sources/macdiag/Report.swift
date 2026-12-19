import Foundation

// Informe explicable en JSON y Markdown, junto a la instantánea de la que sale.

struct Report: Codable {
    var schemaVersion = 1
    let generatedAt: Date
    let snapshotFile: String
    let system: SystemInfo?
    let conditions: PowerState?
    /// El hallazgo más grave decide el resumen; nil si no hay ninguno.
    let verdict: Verdict?
    /// Del más grave al menos grave.
    let findings: [Finding]
    /// Métricas sin fuente y por qué: de ellas no se concluye nada.
    let unavailable: [String]
    /// Archivos de resultados/ o evidencia/ que no se han podido leer.
    let unreadFiles: [String]
    /// La última prueba de estrés completa, para la tabla por pasos.
    let stressFile: String?
    let stressSteps: [StepSummary]
}

extension Report {
    /// Los hallazgos de un componente, del más grave al menos grave.
    func findings(of component: Component) -> [Finding] { findings.filter { Component(area: $0.area) == component } }
}

func reportDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

private func markdown(_ report: Report) -> String {
    var md = ["# Diagnóstico del SoC", "",
              "Generado el \(reportDate(report.generatedAt)) a partir de `\(report.snapshotFile)` y del historial de"
              + " `resultados/`.", "", "## Equipo y condiciones", ""]
    if let system = report.system {
        let validated = system.modelValidated
            ? "modelo de referencia" : "**modelo no validado**: las reglas no se han calibrado en este equipo"
        let cores = system.perfLevels.map { "\($0.cores) \($0.name)" }.joined(separator: " + ")
        md += ["- \(system.model) (\(validated)), \(system.chip), \(cores), \(system.memoryBytes >> 30) GB",
               "- macOS \(system.macosVersion) (\(system.macosBuild)), \(system.uptimeSeconds / 3600) h desde el arranque"]
    }
    if let power = report.conditions {
        let battery = power.batteryPercent.map { ", batería al \($0) %" } ?? ""
        let lowPower = power.lowPowerMode ? ", modo de bajo consumo" : ""
        md.append("- Al medir: \(power.source)\(battery), estado térmico \(power.thermalState)\(lowPower)")
    }
    let counts = Verdict.allCases.reversed().compactMap { verdict -> String? in
        let n = report.findings.filter { $0.verdict == verdict }.count
        return n > 0 ? "\(n) «\(verdict.label.lowercased())»" : nil
    }
    md += ["", "## Resumen", "",
           "**\(report.verdict?.label ?? "Sin datos").** Hallazgos: \(counts.joined(separator: ", ")); "
           + "\(report.unavailable.count) métricas no disponibles, de las que no se concluye nada."
           + (report.unreadFiles.isEmpty ? "" : " **\(report.unreadFiles.count) archivos no leídos**, al final."),
           "", "«Sin evidencia de problemas» no es una garantía: describe lo que se ha podido medir.", "",
           "## Hallazgos", ""]
    for component in Component.allCases {
        let findings = report.findings(of: component)
        guard let worst = findings.first?.verdict else { continue }
        md += ["### \(component.rawValue): \(worst.label.lowercased())", ""]
        for finding in findings {
            md.append("- **\(finding.title)** (\(finding.verdict.label.lowercased()), confianza \(finding.confidence.rawValue))")
            md += finding.evidence.map { "  - \($0)" }
            if let context = finding.context { md.append("  - Contexto: \(context)") }
            if let recommendation = finding.recommendation { md.append("  - **Qué hacer:** \(recommendation)") }
            md.append("  - Fuentes: \(finding.sources.map { "`\($0)`" }.joined(separator: ", "))")
        }
        md.append("")
    }
    if let file = report.stressFile {
        md += ["## Prueba de estrés por pasos (`\(file)`)", "",
               "Medias de la segunda mitad de cada paso, con los despachos de la GPU llevados a un mismo tamaño. «Al empezar» "
               + "son los primeros 20 s: con todo a la vez, macOS baja los núcleos P al calentarse el chip y puede llegar "
               + "a pararlos.", "",
               "| Paso | s | CPU W | GPU W | Total W | Total W al empezar | Núcleos P %, al empezar → después | Die máx. °C | Presión térmica | Unidades/s | Errores |",
               "|---|---|---|---|---|---|---|---|---|---|---|"]
        for step in report.stressSteps {
            let watts = [step.cpuW, step.gpuW, step.combinedW, step.combinedWStart].map { num($0, 2) }
            let pCores = [step.clusterActivePercentStart, step.clusterActivePercent]
                .map { num($0?.first { $0.key.hasPrefix("P") }?.value) }.joined(separator: " → ")
            let rates = step.unitsPerSecond.sorted { $0.key < $1.key }.map { "\($0.key) \(num($0.value))" }
            md.append("| \(step.name) | \(num(step.seconds)) | \(watts.joined(separator: " | ")) | \(pCores) | "
                      + "\(num(step.socDieMaxC)) | \(step.thermalPressures.joined(separator: " → ")) | "
                      + "\(rates.isEmpty ? "—" : rates.joined(separator: ", ")) | \(step.mismatches) |")
        }
        md.append("")
    }
    md += ["## Métricas no disponibles", ""] + report.unavailable.map { "- \($0)" }
    if !report.unreadFiles.isEmpty {
        md += ["", "## Archivos no leídos", ""] + report.unreadFiles.map { "- \($0)" }
    }
    md += ["", "## Anexo técnico", "",
           "Los mismos datos en JSON, junto a este archivo; los valores completos, en los JSON de `resultados/`.", ""]
    return md.joined(separator: "\n")
}

/// Escribe `resultados/informe-<fecha>.json` y `.md` con la misma fecha que la instantánea, y devuelve el informe.
func saveReport(_ snapshot: Snapshot, snapshotFile: String, baseDir: URL, identity: Identity) throws -> Report {
    let collected = diagnose(snapshot, snapshotFile: snapshotFile, baseDir: baseDir)
    let report = Report(
        generatedAt: Date(), snapshotFile: snapshotFile, system: snapshot.system.data,
        conditions: snapshot.power.data, verdict: collected.findings.map(\.verdict).max(),
        findings: collected.findings.sorted { $0.verdict > $1.verdict }, unavailable: collected.unavailable,
        unreadFiles: collected.unreadFiles, stressFile: collected.stressFile, stressSteps: collected.stressSteps)
    let name = "resultados/informe-\(fileStamp(snapshot.takenAt))"
    // El Markdown se comprueba antes de escribir nada: o se guardan los dos, o ninguno.
    let text = Data(markdown(report).utf8)
    let leaks = identity.leaks(in: text)
    guard leaks.isEmpty else { throw ProbeError("el Markdown contiene \(leaks.joined(separator: ", "))") }
    try saveJSON(report, as: name + ".json", baseDir: baseDir, identity: identity)
    try text.write(to: baseDir.appendingPathComponent(name + ".md"), options: .atomic)
    return report
}
