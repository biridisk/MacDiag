import Foundation
import IOKit

/// El controlador del sistema: solo lee claves, sin root. Lo usa un solo hilo a la vez.
final class SMC: @unchecked Sendable {
    private let connection: io_connect_t

    init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else { throw Unavailable(reason: "no hay SMC en este equipo") }
        defer { IOObjectRelease(service) }
        var connection: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == KERN_SUCCESS else { throw ProbeError("no se pudo abrir el SMC (kern_return \(kr))") }
        self.connection = connection
    }

    deinit { IOServiceClose(connection) }

    /// Las claves de tipo «flt ».
    func float(_ key: String) -> Double? { value(key, as: Float.self).map(Double.init) }

    /// Las claves de tipo «si16».
    func int16(_ key: String) -> Int64? { value(key, as: Int16.self).map(Int64.init) }

    /// nil si el equipo no tiene la clave. Estructura de 80 bytes: clave en 0, tamaño en 28, resultado en 40, orden en 42 y
    /// datos en 48.
    private func value<T>(_ key: String, as type: T.Type) -> T? {
        let readKey: UInt8 = 5, handleEvent: UInt32 = 2
        var input = [UInt8](repeating: 0, count: 80), output = input, size = output.count
        input.withUnsafeMutableBytes {
            $0.storeBytes(of: key.utf8.reduce(0) { $0 << 8 | UInt32($1) }, toByteOffset: 0, as: UInt32.self)
            $0.storeBytes(of: UInt32(MemoryLayout<T>.size), toByteOffset: 28, as: UInt32.self)
            $0[42] = readKey
        }
        guard IOConnectCallStructMethod(connection, handleEvent, input, input.count, &output, &size) == KERN_SUCCESS,
              output[40] == 0 else { return nil }
        return output.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 48, as: T.self) }
    }
}
