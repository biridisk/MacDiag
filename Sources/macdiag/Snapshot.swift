import Foundation

// La instantánea: lee todas las fuentes una vez, la guarda y, si se pide, escribe el informe.

protocol SectionStatus {
    var status: Status { get }
    var reason: String? { get }
}
extension Section: SectionStatus {}

struct Snapshot: Encodable {
    let schemaVersion = 2
    let takenAt: Date
    let idlePower: Section<IdlePower>
    let system: Section<SystemInfo>
    let power: Section<PowerState>
    let memory: Section<MemoryState>
    let battery: Section<Battery>
    let gpu: Section<GPU>
    let temperatures: Section<Temperatures>
    let ssd: Section<SSD>
    let evidence: Section<Evidence>
    let log: Section<LogSummary>
    let reports: Section<Reports>
    /// Datos identificativos que no se pudieron obtener y no se han podido buscar en el resultado.
    let uncheckedIdentity: [String]
}

func takeSnapshot(_ options: Options, identity: Identity) -> ExitCode {
    let baseDir = options.baseDir
    let takenAt = Date()
    let snapshot = Snapshot(
        takenAt: takenAt,
        // La primera: las demás lecturas gastan CPU.
        idlePower: probe("IOReport (Energy Model)") { try readIdlePower() },
        system: probe("sysctl") { try readSystem() },
        power: probe("IOPowerSources, ProcessInfo") { try readPower() },
        memory: probe("host_statistics64, sysctl") { try readMemory() },
        battery: probe("IOKit AppleSmartBattery") { try readBattery() },
        gpu: probe("IOKit IOAccelerator, Metal") { try readGPU() },
        temperatures: probe("sensores HID (API privada)") { try readTemperatures() },
        ssd: probe("smartctl -j -i -H -A disk0") { try readSSD() },
        evidence: probe("DiagnosticReports, PanicReporter") {
            try readEvidence(identity: identity, archiveDir: baseDir.appendingPathComponent("evidencia"))
        },
        log: probe("log show (24 h, IONVMeFamily y thermalmonitord)") { try readLogSummary(identity: identity) },
        reports: probe("evidencia/ (spindump -i)") {
            guard options.readReports else {
                throw Unavailable(reason: "no se ha leído: marca «Leer los informes de fallo» para incluirlo")
            }
            return try readReports(archiveDir: baseDir.appendingPathComponent("evidencia"), identity: identity)
        },
        uncheckedIdentity: identity.unchecked)

    let snapshotName = "snapshot-\(fileStamp(takenAt)).json"
    let output = "resultados/" + snapshotName
    do {
        try saveJSON(snapshot, as: output, baseDir: baseDir, identity: identity)
    } catch {
        print("No se guarda la instantánea: \(identity.redact(describe(error))).")
        return .problems
    }

    let rows: [(String, any SectionStatus)] = [
        ("potencia", snapshot.idlePower), ("sistema", snapshot.system), ("energía", snapshot.power),
        ("memoria", snapshot.memory), ("batería", snapshot.battery), ("GPU", snapshot.gpu),
        ("temperaturas", snapshot.temperatures), ("SSD", snapshot.ssd), ("evidencia", snapshot.evidence),
        ("registro", snapshot.log),
        ("informes", snapshot.reports),
    ]
    for (name, section) in rows {
        let detail = section.reason.map { ": \($0)" } ?? ""
        print("  \(name): \(section.status.rawValue)\(detail)")
    }
    var problems: [String] = []
    if let evidence = snapshot.evidence.data {
        if !evidence.newlyArchived.isEmpty {
            print("  \(evidence.newlyArchived.count) informes nuevos copiados a evidencia/ (en bruto: no compartir).")
        }
        problems += evidence.problems
    }
    problems += (snapshot.reports.data?.notRead ?? []).map { "informe no leído: \($0)" }
    for warning in snapshot.ssd.data?.smartctlWarnings ?? [] {
        print("  AVISO del SSD: \(warning)")
    }
    if !identity.unchecked.isEmpty {
        problems.append("sin comprobar en el resultado: \(identity.unchecked.joined(separator: ", "))")
    }
    problems += rows.filter { $0.1.status == .error }.map { "la sección \($0.0) ha fallado" }
    var reportLine: String?
    if options.writeReport {
        do {
            let report = try saveReport(snapshot, snapshotFile: snapshotName, baseDir: baseDir, identity: identity)
            reportLine = "Diagnóstico: \(report.verdict?.label ?? "Sin datos") → resultados/informe-\(fileStamp(takenAt)).md"
            // Un archivo antiguo ilegible no es un fallo de esta ejecución: queda listado en el informe.
            if !report.unreadFiles.isEmpty {
                print("  \(report.unreadFiles.count) archivos no leídos para el informe (lista al final del informe).")
            }
        } catch {
            problems.append("no se guarda el informe: \(identity.redact(describe(error)))")
        }
    }
    for problem in problems {
        printReason(problem)
    }
    print("Instantánea en \(output)")
    reportLine.map { print($0) }
    return problems.isEmpty ? .ok : .problems
}
