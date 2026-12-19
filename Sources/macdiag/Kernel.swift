import Foundation
import IOKit

// Lectura de sysctl y del registro de IOKit: las dos fuentes de bajo nivel que no necesitan procesos.

private func sysctlBytes(_ name: String) throws -> [UInt8] {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0 else {
        if errno == ENOENT { throw Unavailable(reason: "sysctl \(name) no existe") }
        throw ProbeError("sysctl \(name): \(String(cString: strerror(errno)))")
    }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
        throw ProbeError("sysctl \(name): \(String(cString: strerror(errno)))")
    }
    return Array(buffer.prefix(size))
}

func sysctlString(_ name: String) throws -> String {
    String(decoding: try sysctlBytes(name).prefix { $0 != 0 }, as: UTF8.self)
}

func sysctlInt(_ name: String) throws -> Int64 {
    let bytes = try sysctlBytes(name)
    switch bytes.count {
    case 4: return Int64(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    case 8: return bytes.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    default: throw ProbeError("sysctl \(name): tamaño inesperado \(bytes.count)")
    }
}

/// Para las sysctl que devuelven una estructura C (`kern.boottime`, `vm.swapusage`).
func sysctlStruct<T>(_ name: String, as type: T.Type) throws -> T {
    let bytes = try sysctlBytes(name)
    guard bytes.count == MemoryLayout<T>.size else {
        throw ProbeError("sysctl \(name): tamaño inesperado \(bytes.count)")
    }
    return bytes.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
}

/// Un símbolo de una API privada: si falta en esta versión de macOS, la fuente no está disponible.
func symbol<T>(_ library: UnsafeMutableRawPointer, _ name: String, as type: T.Type) throws -> T {
    guard let pointer = dlsym(library, name) else {
        throw Unavailable(reason: "\(name) no existe en esta versión de macOS")
    }
    return unsafeBitCast(pointer, to: type)
}

/// Propiedades del primer servicio de IOKit de la clase dada (o de una subclase).
func ioProperties(ofClass className: String) throws -> [String: Any] {
    try ioProperties(IOServiceMatching(className), className)
}

/// Propiedades del primer servicio de IOKit que cumple `matching`; `name` es para los errores.
func ioProperties(_ matching: CFMutableDictionary?, _ name: String) throws -> [String: Any] {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard service != IO_OBJECT_NULL else {
        throw Unavailable(reason: "no hay ningún servicio \(name) en este equipo")
    }
    defer { IOObjectRelease(service) }
    var props: Unmanaged<CFMutableDictionary>?
    let kr = IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0)
    guard kr == KERN_SUCCESS, let dict = props?.takeRetainedValue() as? [String: Any] else {
        throw ProbeError("no se pudieron leer las propiedades de \(name) (kern_return \(kr))")
    }
    return dict
}

/// Los enteros de IOKit pueden venir como CFNumber con signo que otras herramientas imprimen sin signo
/// (la corriente de la batería): `int64Value` los devuelve con su signo.
func ioInt(_ dict: [String: Any], _ key: String) -> Int64? {
    (dict[key] as? NSNumber)?.int64Value
}
