import Foundation
import SystemConfiguration

/// Los datos que identifican al equipo o a la persona. Solo viven en memoria: sirven para quitarlos de
/// los nombres de archivo y para comprobar que no aparecen en los resultados. Las comparaciones no
/// distinguen mayúsculas ni acentos: macOS no siempre escribe el nombre igual.
struct Identity {
    private let entries: [(label: String, value: String?)]
    private var known: [String] { entries.compactMap { $0.value.flatMap { $0.isEmpty ? nil : $0 } } }

    static func current() -> Identity {
        let platform = try? ioProperties(ofClass: "IOPlatformExpertDevice")
        return Identity(entries: [
            ("usuario", NSUserName()),
            ("nombre del equipo", SCDynamicStoreCopyComputerName(nil, nil) as String?),
            ("nombre local", SCDynamicStoreCopyLocalHostName(nil) as String?),
            ("nombre de red", ProcessInfo.processInfo.hostName),
            ("número de serie", platform?["IOPlatformSerialNumber"] as? String),
            ("UUID de hardware", platform?["IOPlatformUUID"] as? String),
        ])
    }

    /// Los datos que no se pudieron obtener y que, por tanto, no se comprueban.
    var unchecked: [String] { entries.filter { ($0.value ?? "").isEmpty }.map(\.label) }

    /// Los informes de macOS llevan el nombre del equipo en el nombre del archivo.
    func redact(_ text: String) -> String {
        known.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "equipo", options: [.caseInsensitive, .diacriticInsensitive])
        }
    }

    /// Los datos de hasta tres caracteres, como palabra completa: un usuario «mac» no aparece en «macos_version».
    func leaks(in data: Data) -> [String] {
        // Los saltos de línea escapados del JSON pegarían su «n» a la palabra siguiente.
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\n", with: "  ")
            .replacingOccurrences(of: "\\t", with: "  ")
        return entries.filter { entry in
            guard let value = entry.value, !value.isEmpty else { return false }
            var from = text.startIndex
            while let found = text.range(of: value, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: from..<text.endIndex) {
                let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : " "
                let after = found.upperBound < text.endIndex ? text[found.upperBound] : " "
                if value.count > 3 || ![before, after].contains(where: { $0.isLetter || $0.isNumber || $0 == "_" }) { return true }
                from = found.upperBound
            }
            return false
        }.map(\.label)
    }
}
