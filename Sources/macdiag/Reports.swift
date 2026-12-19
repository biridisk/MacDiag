import Foundation

// Contenido de los informes archivados en evidencia/: solo con --leer-informes (permiso).
// Se leen las copias, no los originales, para que el historial siga completo cuando macOS los borre.

struct PanicRecord: Encodable {
    let file: String
    let modified: Date
    let panicString: String?
    /// Para el aviso `.contents.panic`: si el informe completo al que apunta sigue en el sistema.
    let fullReportExists: Bool?
    /// Por qué no hay `panicString`, si no lo hay.
    let note: String?
}

struct StallProcess: Encodable {
    let name: String
    let secondsSinceLaunch: Int?
}

struct ShutdownStall: Encodable {
    let file: String
    let date: Date
    let uptimeSeconds: Int
    /// nil si el equipo no había entrado en reposo desde el arranque.
    let secondsSinceWake: Int?
    /// Procesos vivos al apagar cuyo ejecutable no es de macOS: los sospechosos de retrasar el apagado.
    let nonSystemProcesses: [StallProcess]
    let systemProcesses: Int
}

struct Reports: Encodable {
    let panics: [PanicRecord]
    let shutdownStalls: [ShutdownStall]
    /// Archivos de evidencia/ que no se han podido leer o que no son de un tipo conocido, con el motivo.
    let notRead: [String]
}

/// Carpetas de ejecutables de macOS. `/usr/local/` no está: ahí instala Homebrew.
private let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/usr/lib/", "/sbin/", "/bin/",
                              "/Library/Apple/"]

/// Campo «Nombre:   valor» de la cabecera de un informe de spindump.
private func field(_ name: String, in lines: [Substring]) -> String? {
    lines.first { $0.hasPrefix(name + ":") }
        .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
}

/// «276020s» → 276020; nil si no tiene esa forma.
private func seconds(_ text: String?) -> Int? {
    guard let word = text?.split(separator: " ").first, word.hasSuffix("s") else { return nil }
    return Int(word.dropLast())
}

/// Un apagado atascado se convierte a texto con `spindump -i`, sin sudo. Comprobado el 17-dic-2026:
/// - con `-stdout` spindump deja además una copia legible por todos en /tmp; `-noFile` no escribe nada;
/// - al simbolizar se conecta a la red; las pilas no hacen falta, solo la cabecera y los procesos.
private func readStall(_ url: URL, identity: Identity) throws -> ShutdownStall {
    let result = try run(["/usr/sbin/spindump", "-i", url.path, "-noFile", "-noSymbolicate", "-noBulkSymbolication"],
                         timeout: 60)
    guard result.status == 0 else {
        throw ProbeError("spindump -i \(url.lastPathComponent) salió con \(result.status): \(result.stderr.prefix(200))")
    }
    let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n")
    let dateFormat = DateFormatter()
    dateFormat.locale = Locale(identifier: "en_US_POSIX")
    dateFormat.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS Z"
    guard field("Event", in: lines) == "shutdown stall",
          let date = field("Date/Time", in: lines).flatMap(dateFormat.date),
          let uptime = seconds(field("Time Since Boot", in: lines)) else {
        throw ProbeError("\(url.lastPathComponent): cabecera de spindump no reconocida")
    }
    // «n/a (machine hasn't slept)» es el único vacío legítimo.
    let wakeField = field("Time Since Wake", in: lines)
    let sinceWake = seconds(wakeField)
    guard sinceWake != nil || wakeField?.hasPrefix("n/a") == true else {
        throw ProbeError("\(url.lastPathComponent): «Time Since Wake» no reconocido")
    }

    // Cada proceso abre un bloque con «Process: nombre [pid]» y aparece dos veces en el informe, a veces
    // con «[unique pid N]» detrás: se identifica por el nombre y el primer [pid].
    var processes: [String: (path: String?, sinceLaunch: Int?)] = [:]
    var current: String?
    for line in lines {
        if line.hasPrefix("Process:") {
            let text = line.dropFirst("Process:".count).trimmingCharacters(in: .whitespaces)
            current = text.range(of: #"^.*? \[\d+\]"#, options: .regularExpression).map { String(text[$0]) } ?? text
            if let current, processes[current] == nil { processes[current] = (nil, nil) }
        } else if let current, line.hasPrefix("Path:") {
            if processes[current]?.path == nil {
                processes[current]?.path = line.dropFirst("Path:".count).trimmingCharacters(in: .whitespaces)
            }
        } else if let current, line.hasPrefix("Time Since Fork:") {
            processes[current]?.sinceLaunch = seconds(line.dropFirst("Time Since Fork:".count)
                .trimmingCharacters(in: .whitespaces))
        }
    }
    guard !processes.isEmpty else { throw ProbeError("\(url.lastPathComponent): ningún proceso en el informe") }

    // Del sistema: kernel_task (no tiene ruta) y los ejecutables de macOS. Cualquier otro, también uno sin
    // ruta, es sospechoso. La ruta no se guarda: lleva el nombre de usuario.
    let nonSystem = processes.filter { key, value in
        guard let path = value.path else { return !key.hasPrefix("kernel_task ") }
        return !systemPrefixes.contains { path.hasPrefix($0) }
    }
    return ShutdownStall(
        file: url.lastPathComponent, date: date, uptimeSeconds: uptime,
        secondsSinceWake: sinceWake,
        nonSystemProcesses: nonSystem.map { key, value in
            let name = key.replacingOccurrences(of: #" \[\d+\]$"#, with: "", options: .regularExpression)
            return StallProcess(name: identity.redact(name), secondsSinceLaunch: value.sinceLaunch)
        }.sorted { $0.name < $1.name },
        systemProcesses: processes.count - nonSystem.count)
}

/// El aviso `.contents.panic` (JSON verificado en la referencia): conserva el `panic_string` aunque el
/// informe completo ya no exista.
private func readPanicNotice(_ url: URL, modified: Date, identity: Identity) throws -> PanicRecord {
    guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
        throw ProbeError("\(url.lastPathComponent) no es un objeto JSON")
    }
    let panicString = json["panic_string"] as? String
    return PanicRecord(file: url.lastPathComponent, modified: modified,
                       panicString: panicString.map(identity.redact),
                       fullReportExists: (json["log_path"] as? String).map(FileManager.default.fileExists),
                       note: panicString == nil ? "aviso sin panic_string" : nil)
}

/// Informe de panic completo: una línea de cabecera JSON y el cuerpo JSON con `panicString`. Formato sin
/// verificar en la referencia (no queda ningún informe): si no encaja, se dice en `note` y por qué.
private func readPanicReport(_ url: URL, modified: Date, identity: Identity) throws -> PanicRecord {
    let parts = try Data(contentsOf: url).split(separator: UInt8(ascii: "\n"), maxSplits: 1)
    func record(_ panicString: String?, note: String?) -> PanicRecord {
        PanicRecord(file: url.lastPathComponent, modified: modified, panicString: panicString.map(identity.redact),
                    fullReportExists: nil, note: note.map { "formato no reconocido (\($0)): revisar a mano" })
    }
    guard parts.count == 2 else { return record(nil, note: "no hay cabecera y cuerpo") }
    guard let body = try? JSONSerialization.jsonObject(with: Data(parts[1])) as? [String: Any] else {
        return record(nil, note: "el cuerpo no es un objeto JSON")
    }
    guard let panicString = body["panicString"] as? String else { return record(nil, note: "sin panicString") }
    return record(panicString, note: nil)
}

/// Informes de panic según su nombre: `.panic`, o `.ips` con «panic» en el nombre.
private func isPanicReport(_ name: String) -> Bool {
    let lower = name.lowercased()
    return lower.hasSuffix(".panic") || (lower.hasSuffix(".ips") && lower.contains("panic"))
}

/// Cada archivo se lee por separado: uno ilegible se apunta en `notRead` y no se pierden los demás.
func readReports(archiveDir: URL, identity: Identity) throws -> Reports {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
    let urls = try FileManager.default.contentsOfDirectory(at: archiveDir, includingPropertiesForKeys: Array(keys))
        .filter { !$0.lastPathComponent.hasPrefix(".") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    var panics: [PanicRecord] = []
    var stalls: [ShutdownStall] = []
    var notRead: [String] = []
    for url in urls {
        let name = url.lastPathComponent
        do {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, let modified = values.contentModificationDate else {
                notRead.append("\(name): no es un archivo normal")
                continue
            }
            if name.hasPrefix("contents.panic-") {
                panics.append(try readPanicNotice(url, modified: modified, identity: identity))
            } else if name.hasSuffix(".shutdownStall") {
                stalls.append(try readStall(url, identity: identity))
            } else if isPanicReport(name) {
                panics.append(try readPanicReport(url, modified: modified, identity: identity))
            } else {
                notRead.append("\(name): tipo de informe desconocido")
            }
        } catch {
            // Solo el nombre del archivo y la descripción: el error completo lleva la ruta, con el usuario.
            let reason = (error as? ProbeError)?.description ?? (error as NSError).localizedDescription
            notRead.append(identity.redact("\(name): \(reason)"))
        }
    }
    return Reports(panics: panics, shutdownStalls: stalls, notRead: notRead)
}
