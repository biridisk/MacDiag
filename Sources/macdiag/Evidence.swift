import Foundation

// Informes de fallo: se listan (nombre, fecha, tamaño) sin leer su contenido, y se copian a un archivo
// local porque macOS los borra en unos 30 días.

struct CrashReport: Encodable {
    let location: String
    let name: String
    let kind: String
    let modified: Date
    let sizeBytes: Int64
}

struct Evidence: Encodable {
    let reports: [CrashReport]
    /// Fecha de `.contents.panic`: el aviso del último panic, que sobrevive al informe.
    let panicNotice: Date?
    /// Carpetas o informes que no se pudieron leer, o que no son archivos normales.
    let unreadableLocations: [String]
    let newlyArchived: [String]
    let archiveFailures: [String]

    var problems: [String] {
        unreadableLocations.map { "no se pudo leer \($0)" } + archiveFailures.map { "no se pudo archivar \($0)" }
    }
}

private let locations: [(label: String, path: String)] = {
    let user = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Logs/DiagnosticReports"
    return [("sistema", "/Library/Logs/DiagnosticReports"),
            ("sistema/Retired", "/Library/Logs/DiagnosticReports/Retired"),
            ("PanicReporter", "/var/db/PanicReporter"),
            ("usuario", user),
            ("usuario/Retired", user + "/Retired")]
}()

private let panicNoticePath = "/Library/Logs/DiagnosticReports/.contents.panic"

/// Solo panics, apagados atascados y los .ips de kernel o GPU: otros informes no son del SoC.
private func kind(of name: String) -> String? {
    let lower = name.lowercased()
    if lower.hasSuffix(".panic") { return "panic" }
    if lower.hasSuffix(".shutdownstall") { return "apagado_atascado" }
    guard lower.hasSuffix(".ips") else { return nil }
    return ["panic", "socd", "kernel", "gpu"].first { lower.contains($0) }
}

/// Fecha y tamaño de un archivo normal; nil si no se puede leer o es otra cosa (un enlace, por ejemplo).
private func regularFile(_ path: String) -> (modified: Date, size: Int64)? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          attrs[.type] as? FileAttributeType == .typeRegular,
          let modified = attrs[.modificationDate] as? Date,
          let size = (attrs[.size] as? NSNumber)?.int64Value else { return nil }
    return (modified, size)
}

func readEvidence(identity: Identity, archiveDir: URL) throws -> Evidence {
    let fm = FileManager.default
    var reports: [CrashReport] = []
    var unreadable: [String] = []
    var toArchive: [(source: String, name: String, size: Int64)] = []

    for (label, path) in locations where fm.fileExists(atPath: path) {
        guard let names = try? fm.contentsOfDirectory(atPath: path) else {
            unreadable.append(label)
            continue
        }
        for name in names.sorted() {
            guard !name.hasPrefix("."), let kind = kind(of: name) else { continue }
            let cleanName = identity.redact(name)
            guard let file = regularFile(path + "/" + name) else {
                unreadable.append("\(label)/\(cleanName)")
                continue
            }
            reports.append(CrashReport(location: label, name: cleanName, kind: kind,
                                       modified: file.modified, sizeBytes: file.size))
            // La ubicación va delante para que no choquen dos informes con el mismo nombre.
            let archiveName = label.replacingOccurrences(of: "/", with: "_") + "_" + cleanName
            toArchive.append((path + "/" + name, archiveName, file.size))
        }
    }

    var panicNotice: Date?
    if fm.fileExists(atPath: panicNoticePath) {
        if let file = regularFile(panicNoticePath) {
            panicNotice = file.modified
            toArchive.append((panicNoticePath, "contents.panic-\(fileStamp(file.modified)).json", file.size))
        } else {
            unreadable.append("sistema/.contents.panic")
        }
    }

    try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var archived: [String] = []
    var failures: [String] = []
    for (source, name, size) in toArchive {
        let destination = archiveDir.appendingPathComponent(name).path
        if let existing = regularFile(destination) {
            if existing.size != size { failures.append("\(name): ya archivado con otro tamaño") }
            continue
        }
        do {
            try fm.copyItem(atPath: source, toPath: destination)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination)
            archived.append(name)
        } catch {
            failures.append(identity.redact("\(name): \((error as NSError).localizedDescription)"))
        }
    }

    return Evidence(reports: reports, panicNotice: panicNotice, unreadableLocations: unreadable,
                    newlyArchived: archived, archiveFailures: failures)
}
