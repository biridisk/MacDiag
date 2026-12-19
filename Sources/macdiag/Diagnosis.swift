import Foundation

// Reglas de diagnóstico sobre la instantánea recién tomada y el historial de resultados/.
// La línea base de cada medida es la mediana de las pruebas completas anteriores del propio equipo.

/// Clasificación de un hallazgo, de menos a más grave.
enum Verdict: String, Codable, CaseIterable, Comparable {
    case noProblem = "sin_evidencia_de_problemas"
    case usagePattern = "patron_de_uso"
    case attention = "atencion"
    case possibleFault = "evidencia_de_posible_fallo"

    var label: String {
        switch self {
        case .noProblem: "Sin evidencia de problemas"
        case .usagePattern: "Patrón de uso"
        case .attention: "Atención"
        case .possibleFault: "Evidencia de posible fallo"
        }
    }

    static func < (a: Verdict, b: Verdict) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// Apartado 12.1. «Sin datos» no es un nivel de un hallazgo: sin fuente no se concluye nada y la métrica va a
/// la lista de no disponibles.
enum Confidence: String, Codable {
    case high = "alta"
    case medium = "media"
    case low = "baja"
}

struct Finding: Codable {
    let area: String
    let title: String
    let verdict: Verdict
    let confidence: Confidence
    /// Lo observado, con sus valores.
    let evidence: [String]
    let context: String?
    let recommendation: String?
    /// Archivos de resultados/ o evidencia/ de los que sale.
    let sources: [String]
}

/// Lo que reúnen las reglas.
struct Collected {
    var findings: [Finding] = []
    var unavailable: [String] = []
    var unreadFiles: [String] = []
    var stressFile: String?
    var stressSteps: [StepSummary] = []
}

// MARK: Historial

/// Una ejecución anterior leída de resultados/.
struct Run<T> {
    let file: String
    let data: T
}

/// Solo la potencia en reposo: falta en las instantáneas anteriores al 18-dic-2026, que la medían con powermetrics.
struct SnapshotRun: Decodable {
    let idlePower: Section<IdlePower>?
}

func readResult<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(type, from: Data(contentsOf: url))
}

/// «2026-12-18 09:01» a partir de `estabilidad-20261218-090141.json`: en los textos, la fecha y no el archivo.
func testDate(_ file: String) -> String {
    let parts = file.split { "-.".contains($0) }.suffix(3).map { Array($0) }
    guard parts.count == 3, parts[0].count == 8, parts[1].count == 6 else { return file }
    return "\(String(parts[0][0..<4]))-\(String(parts[0][4..<6]))-\(String(parts[0][6..<8])) "
        + "\(String(parts[1][0..<2])):\(String(parts[1][2..<4]))"
}

/// Los `<prefijo>-<fecha>.json` de resultados/, del más antiguo al más reciente (la fecha del nombre ordena).
/// Uno ilegible se apunta en `unread` y no se pierden los demás.
func loadRuns<T: Decodable>(_ prefix: String, in dir: URL, unread: inout [String]) -> [Run<T>] {
    // localizedDescription y no el error entero: este lleva la ruta completa, con el usuario.
    let names: [String]
    do {
        names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(prefix + "-") && $0.hasSuffix(".json") }
            .sorted()
    } catch {
        unread.append("\(prefix): \((error as NSError).localizedDescription)")
        return []
    }
    return names.compactMap { name in
        do {
            return Run(file: name, data: try readResult(T.self, dir.appendingPathComponent(name)))
        } catch let error as DecodingError {
            unread.append("\(name.dropLast(".json".count)): formato distinto del esperado (\(String(describing: error).prefix(300)))")
        } catch {
            unread.append("\(name.dropLast(".json".count)): \((error as NSError).localizedDescription)")
        }
        return nil
    }
}

// MARK: Números

private func median(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
}

/// Una medida frente a su línea base: la mediana de las anteriores, si hay al menos dos. Es anómala si es
/// `worseBy` veces peor (más baja si `higherIsBetter`, más alta si no).
func compare(_ name: String, unit: String, digits: Int = 0, latest: Double, previous: [Double],
                     higherIsBetter: Bool, worseBy: Double) -> (line: String, anomalous: Bool) {
    let value = "\(name): \(num(latest, digits)) \(unit)"
    guard previous.count >= 2, let base = median(previous), base > 0 else {
        return ("\(value) (sin línea base: hacen falta dos pruebas completas anteriores)", false)
    }
    let ratio = higherIsBetter ? base / latest : latest / base
    return ("\(value) (línea base \(num(base, digits)) \(unit), mediana de \(previous.count))", ratio >= worseBy)
}

/// Peor que esto respecto a la línea base es anómalo en las medidas de rendimiento.
let performanceWorseBy = 1 / 0.75

// MARK: Reglas

/// SMART de la instantánea (rangos de NVMe): errores de datos, reserva bajo su umbral o aviso crítico.
private func smartFinding(_ ssd: Section<SSD>, snapshotFile: String, into c: inout Collected) {
    guard let smart = ssd.data else {
        c.unavailable.append("SMART del SSD: \(ssd.reason ?? ssd.status.rawValue)")
        return
    }
    let health = smart.health
    let missing = smart.missingKeys
    if !missing.isEmpty { c.unavailable.append("SMART del SSD sin \(missing.joined(separator: ", "))") }
    let problems = smart.healthGroup.problems
    let facts = [health["percentage_used"].map { "\($0) % de vida usada" }, health["data_units_written"].map { "\(terabytes($0)) escritos" },
                 health["power_on_hours"].map { "\($0) h encendido" },
                 health["unsafe_shutdowns"].map { "\($0) apagados bruscos" }].compactMap { $0 }
    c.findings.append(Finding(
        area: "SSD", title: problems.isEmpty ? "SMART correcto" : "SMART con avisos",
        verdict: problems.isEmpty ? .noProblem : .possibleFault, confidence: missing.isEmpty ? .high : .low,
        evidence: problems + [facts.joined(separator: ", ")],
        context: nil,
        recommendation: problems.isEmpty ? nil : "Haz copia de seguridad ya y consulta al servicio técnico.",
        sources: [snapshotFile]))
}

private func logFinding(_ log: Section<LogSummary>, snapshotFile: String, into c: inout Collected) {
    guard let summary = log.data else {
        c.unavailable.append("Registro del sistema: \(log.reason ?? log.status.rawValue)")
        return
    }
    let unknown = summary.groups.filter { $0.knownNoise == nil }.sorted { $0.count > $1.count }
    let scope = "\(summary.messages) mensajes del SSD y de la gestión térmica en \(summary.hours) h"
    guard !unknown.isEmpty else {
        c.findings.append(Finding(area: "Registro", title: "Solo ruido conocido en el registro", verdict: .noProblem,
                                  confidence: .medium, evidence: ["\(scope), todos de la lista de ruido conocido"],
                                  context: nil, recommendation: nil, sources: [snapshotFile]))
        return
    }
    c.findings.append(Finding(
        area: "Registro", title: "Mensajes sin clasificar en el registro", verdict: .attention, confidence: .low,
        evidence: [scope + ", \(summary.unclassifiedMessages) sin clasificar"]
            + unknown.prefix(5).map { "\($0.process): \($0.message) (×\($0.count))" },
        context: "Sin clasificar no significa fallo: no están en la lista de ruido conocido (apéndice D).",
        recommendation: "Mira si se repiten en las próximas instantáneas; si son normales, añádelos al ruido conocido.",
        sources: [snapshotFile]))
}

/// Dos registros con la misma firma separados menos que esto son el mismo panic (el aviso y su informe).
private let samePanicWindow: TimeInterval = 15 * 60

/// Primera línea del panic con las direcciones unificadas: la firma que se compara entre panics.
private func signature(_ panic: PanicRecord) -> String {
    guard let text = panic.panicString?.split(separator: "\n").first else {
        return "sin contenido (\(panic.note ?? "desconocido"))"
    }
    // El núcleo que lo sufre tampoco forma parte de la firma: el mismo panic puede caer en cualquiera.
    return String(text).replacingOccurrences(of: "0x[0-9a-fA-F]+", with: "0x…", options: .regularExpression)
        .replacingOccurrences(of: "cpu [0-9]+", with: "cpu N", options: .regularExpression)
}

/// Hasta cuándo se han dado por vistos los panics, en <dir>/panics-vistos.txt. Sin el archivo o si no se entiende,
/// ninguno: en la duda se avisa.
struct SeenPanics {
    private let file: URL
    let until: Date

    init(baseDir: URL) {
        file = baseDir.appendingPathComponent("panics-vistos.txt")
        until = (try? String(contentsOf: file, encoding: .utf8)).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
    }

    /// Vistos, los de antes de `date`: lo que enseñaba el informe, no lo que haya pasado después.
    func mark(until date: Date) throws {
        try Data(date.formatted(.iso8601).utf8).write(to: file, options: .atomic)
    }
}

private func panicFindings(_ snapshot: Snapshot, snapshotFile: String, seen: SeenPanics, into c: inout Collected) {
    guard let reports = snapshot.reports.data else {
        c.unavailable.append("Contenido de panics y apagados: \(snapshot.reports.reason ?? "sin leer")")
        if let notice = snapshot.evidence.data?.panicNotice {
            c.findings.append(Finding(
                area: "Panics", title: notice <= seen.until ? "Un panic antiguo, ya visto" : "Hubo un panic sin leer",
                verdict: notice <= seen.until ? .noProblem : .attention, confidence: .low,
                evidence: ["aviso de panic del \(reportDate(notice))"], context: nil,
                recommendation: notice <= seen.until ? nil : "Léelo para saber qué fue.", sources: [snapshotFile]))
        }
        return
    }
    c.unreadFiles += reports.notRead
    // Cada firma, con sus panics agrupados por cercanía en el tiempo.
    var events: [String: [[PanicRecord]]] = [:]
    for panic in reports.panics.sorted(by: { $0.modified < $1.modified }) {
        let key = signature(panic)
        if let last = events[key]?.last?.last, panic.modified.timeIntervalSince(last.modified) < samePanicWindow {
            events[key]![events[key]!.count - 1].append(panic)
        } else {
            events[key, default: []].append([panic])
        }
    }
    if events.isEmpty {
        c.findings.append(Finding(area: "Panics", title: "Ningún panic archivado", verdict: .noProblem,
                                  confidence: .medium, evidence: ["0 panics en evidencia/"],
                                  context: "evidencia/ solo guarda lo que había al ejecutar macdiag.",
                                  recommendation: nil, sources: ["evidencia/"]))
    }
    for (key, groups) in events.sorted(by: { $0.key < $1.key }) {
        let repeated = groups.count >= 2
        let socd = key.contains("SOCD")
        // Uno aislado se puede dar por visto; si se repite, vuelve a avisar.
        let isSeen = !repeated && groups[0].allSatisfy { $0.modified <= seen.until }
        c.findings.append(Finding(
            area: "Panics",
            title: repeated ? "Panics repetidos con la misma firma" : "Panic aislado\(socd ? " (SOCD)" : "")\(isSeen ? ", ya visto" : "")",
            verdict: repeated ? .possibleFault : isSeen ? .noProblem : .attention, confidence: repeated ? .medium : .low,
            evidence: ["Dice: «\(key)»"] + groups.map { reportDate($0[0].modified) },
            context: socd ? "Un error a bajo nivel que recogió el diagnóstico del propio chip. El texto no dice la causa." : nil,
            recommendation: repeated
                ? "Ejecuta Apple Diagnostics y lleva estos informes al servicio técnico."
                : "Nada si no se repite. Si vuelve a pasar, MacDiag te avisará.",
            sources: groups.flatMap { $0.map(\.file) }))
    }
    stallFindings(reports.shutdownStalls, into: &c)
}

/// Un apagado tan poco después del arranque o del reposo se explica por el uso, no por el equipo.
private let shortlyAfterBoot = 600

private func stallFindings(_ stalls: [ShutdownStall], into c: inout Collected) {
    func line(_ stall: ShutdownStall) -> String {
        let processes = Set(stall.nonSystemProcesses.map { $0.name.components(separatedBy: " (")[0] }).sorted().joined(separator: ", ")
        let alive = processes.isEmpty ? "" : ", vivos: \(processes)"
        let uptime = stall.uptimeSeconds < 3600 ? "\(stall.uptimeSeconds) s" : "\(num(Double(stall.uptimeSeconds) / 3600, 1)) h"
        return "\(reportDate(stall.date)): arrancado hacía \(uptime)\(alive)"
    }
    let withProcess = stalls.filter { !$0.nonSystemProcesses.isEmpty }
    let rest = stalls.filter { $0.nonSystemProcesses.isEmpty }
    let early = { (stall: ShutdownStall) in min(stall.uptimeSeconds, stall.secondsSinceWake ?? .max) < shortlyAfterBoot }
    let afterBoot = rest.filter(early)
    let unexplained = rest.filter { !early($0) }
    let groups: [([ShutdownStall], String, Verdict, Confidence, String)] = [
        (withProcess, "Apagados atascados con procesos de usuario vivos", .usagePattern, .medium,
         "Cierra esos programas antes de apagar."),
        (afterBoot, "Apagados atascados poco después de arrancar o despertar", .usagePattern, .medium,
         "Es normal si se apaga mientras macOS aún termina de arrancar."),
        (unexplained, "Apagados atascados sin causa de uso aparente", .attention, .low,
         "Vigila si se repiten y con qué procesos."),
    ]
    for (list, title, verdict, confidence, recommendation) in groups where !list.isEmpty {
        c.findings.append(Finding(area: "Apagados", title: "\(title) (\(list.count))", verdict: verdict,
                                  confidence: confidence, evidence: list.map(line), context: nil,
                                  recommendation: recommendation, sources: list.map(\.file)))
    }
}

/// Por debajo de esta capacidad respecto a la de diseño, la batería está desgastada (el umbral de Apple).
private let batteryWornPercent: Int64 = 80

private func batteryFinding(_ battery: Section<Battery>, snapshotFile: String, into c: inout Collected) {
    guard let data = battery.data else {
        c.unavailable.append("Batería: \(battery.reason ?? battery.status.rawValue)")
        return
    }
    // En Apple Silicon `MaxCapacity` vale siempre 100: la capacidad real es la bruta frente a la de diseño.
    guard let raw = data.rawMaxCapacityMah, data.designCapacityMah > 0 else {
        c.unavailable.append("Capacidad de la batería: la batería no la da")
        return
    }
    let capacity = raw * 100 / data.designCapacityMah
    let worn = capacity < batteryWornPercent
    c.findings.append(Finding(
        area: "Batería", title: worn ? "Batería desgastada" : "Capacidad de la batería",
        verdict: worn ? .attention : .noProblem, confidence: .high,
        evidence: ["capacidad al \(capacity) % de la de diseño (\(raw) de \(data.designCapacityMah) mAh), "
                   + "\(data.cycleCount) ciclos"],
        context: nil, recommendation: worn ? "Revisa Ajustes del Sistema > Batería y valora cambiarla." : nil,
        sources: [snapshotFile]))
}

/// La potencia en reposo varía mucho: solo es anómala si multiplica su línea base.
private let idlePowerWorseBy = 4.0

private func idlePowerFinding(_ snapshot: Snapshot, snapshotFile: String, history: [Run<SnapshotRun>],
                              into c: inout Collected) {
    guard let latest = snapshot.idlePower.data?.chipMw else {
        c.unavailable.append("Potencia en reposo: \(snapshot.idlePower.reason ?? snapshot.idlePower.status.rawValue)")
        return
    }
    let previous = history.filter { $0.file != snapshotFile }.compactMap { $0.data.idlePower?.data?.chipMw }
    let result = compare("CPU, GPU y Neural Engine", unit: "mW", latest: latest, previous: previous, higherIsBetter: false,
                         worseBy: idlePowerWorseBy)
    c.findings.append(Finding(
        area: "Energía", title: result.anomalous ? "Potencia en reposo alta" : "Potencia en reposo",
        verdict: result.anomalous ? .attention : .noProblem, confidence: previous.count >= 2 ? .medium : .low,
        evidence: [result.line], context: "La instantánea se toma con lo que haya abierto en ese momento.",
        recommendation: result.anomalous
            ? "Si había apps trabajando es un patrón de uso; si no, mira el Monitor de Actividad." : nil,
        sources: [snapshotFile]))
}

/// Aplica todas las reglas a la instantánea recién guardada y al historial de resultados/.
func diagnose(_ snapshot: Snapshot, snapshotFile: String, baseDir: URL) -> Collected {
    let resultsDir = baseDir.appendingPathComponent("resultados")
    var c = Collected()
    stressFindings(loadRuns(TestKind.stress.rawValue, in: resultsDir, unread: &c.unreadFiles), into: &c)
    memoryFindings(loadRuns(TestKind.memory.rawValue, in: resultsDir, unread: &c.unreadFiles), into: &c)
    smartFinding(snapshot.ssd, snapshotFile: snapshotFile, into: &c)
    ssdTestFindings(loadRuns(TestKind.ssd.rawValue, in: resultsDir, unread: &c.unreadFiles), into: &c)
    aneFindings(loadRuns(TestKind.ane.rawValue, in: resultsDir, unread: &c.unreadFiles), into: &c)
    stabilityFindings(loadRuns(TestKind.stability.rawValue, in: resultsDir, unread: &c.unreadFiles), into: &c)
    logFinding(snapshot.log, snapshotFile: snapshotFile, into: &c)
    panicFindings(snapshot, snapshotFile: snapshotFile, seen: SeenPanics(baseDir: baseDir), into: &c)
    batteryFinding(snapshot.battery, snapshotFile: snapshotFile, into: &c)
    idlePowerFinding(snapshot, snapshotFile: snapshotFile,
                     history: loadRuns("snapshot", in: resultsDir, unread: &c.unreadFiles), into: &c)
    return c
}
