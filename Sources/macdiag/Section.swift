import Foundation

/// Una fuente que no existe en este equipo o en esta sesión (sin batería, sin smartctl, sin sudo).
struct Unavailable: Error {
    let reason: String
}

/// Una fuente que existe pero ha fallado o ha devuelto algo con un formato inesperado.
struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum Status: String, Codable {
    case ok
    case unavailable = "no_disponible"
    case error
}

/// Resultado de una fuente: o datos, o el motivo por el que no los hay. Nunca campos inventados.
struct Section<T: Encodable>: Encodable {
    let source: String
    let status: Status
    let reason: String?
    let data: T?
}

func probe<T: Encodable>(_ source: String, _ body: () throws -> T) -> Section<T> {
    do {
        return Section(source: source, status: .ok, reason: nil, data: try body())
    } catch let unavailable as Unavailable {
        return Section(source: source, status: .unavailable, reason: unavailable.reason, data: nil)
    } catch {
        return Section(source: source, status: .error, reason: describe(error), data: nil)
    }
}

/// Para leer las secciones de resultados anteriores (historial del informe).
extension Section: Decodable where T: Decodable {}
