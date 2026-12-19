import Foundation

// Lo que macdiag escribe: números, fechas, errores y archivos JSON.

/// Donde la app y el CLI guardan sus datos, en resultados/ y evidencia/, salvo que se pida otra con --dir.
let defaultDataDir = URL.applicationSupportDirectory.appendingPathComponent("MacDiag")

func num(_ value: Double, _ digits: Int = 0) -> String {
    String(format: "%.\(digits)f", value).replacingOccurrences(of: ".", with: ",")
}

func num(_ value: Double?, _ digits: Int = 0) -> String {
    value.map { num($0, digits) } ?? "—"
}

func fileStamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    return formatter.string(from: date)
}

/// El texto de un error. Los de Foundation, sin su volcado entero: lleva rutas completas, con el usuario.
func describe(_ error: Error) -> String {
    switch error {
    case let error as Unavailable: error.reason
    case let error as ProbeError: error.description
    default: (error as NSError).localizedDescription
    }
}

/// Escribe `value` en JSON en `baseDir/relativePath`, salvo que contenga datos identificativos.
func saveJSON<T: Encodable>(_ value: T, as relativePath: String, baseDir: URL, identity: Identity) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .iso8601
    let json = try encoder.encode(value)
    let leaks = identity.leaks(in: json)
    guard leaks.isEmpty else { throw ProbeError("contiene \(leaks.joined(separator: ", "))") }
    let url = baseDir.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try json.write(to: url, options: .atomic)
}

// MARK: Detalles técnicos de las pruebas

/// Abre cada línea que explica por qué una prueba no ha ido bien; la app la busca para enseñar el motivo.
let reasonMark = "✗ "

/// «3 errores de memoria», o nada si no hay ninguno.
func countedErrors(_ count: Int, _ what: String) -> [String] {
    count == 0 ? [] : [(count == 1 ? "1 error " : "\(count) errores ") + what]
}

func printReason(_ reason: String) { print(reasonMark + reason) }

/// Un apartado con título y un dato por línea, en dos columnas.
func printSection(_ title: String, _ rows: [(name: String, value: String)]) {
    print("\n\(title)")
    let width = (rows.map(\.name.count).max() ?? 0) + 3
    for row in rows { print("  \(row.name.padded(width))\(row.value)") }
}

/// Un apartado con una tabla: la primera columna, a la izquierda; las demás, números a la derecha.
func printTable(_ title: String, header: [String], _ rows: [[String]]) {
    print("\n\(title)")
    let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
    for row in [header] + rows {
        print("  " + row.enumerated().map { column, text in
            column == 0 ? text.padded(widths[0]) : String(repeating: " ", count: widths[column] - text.count) + text
        }.joined(separator: "   "))
    }
}

extension String {
    func padded(_ width: Int) -> String { padding(toLength: max(width, count), withPad: " ", startingAt: 0) }
}
