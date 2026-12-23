import Foundation

// La memoria de cada app, con sus procesos auxiliares, y cuáles han crecido desde que se abrieron.

struct AppMemory {
    let name: String
    let bytes: Int64
    let processes: Int
}

/// Todas las apps y procesos del sistema, de más a menos memoria. Con `top`, que también puede leer los del sistema.
func readAppMemory() throws -> [AppMemory] {
    let result = try run(["/usr/bin/top", "-l", "1", "-n", "10000", "-stats", "pid,mem"], timeout: 10)
    guard result.status == 0 else { throw ProbeError("top: \(result.stderr)") }
    let responsible = try symbol(UnsafeMutableRawPointer(bitPattern: -2)!, "responsibility_get_pid_responsible_for_pid",  // RTLD_DEFAULT
                                 as: (@convention(c) (pid_t) -> pid_t).self)
    var totals: [String: (bytes: Int64, processes: Int)] = [:]
    // Las filas de procesos son las únicas que empiezan por un número y siguen con un tamaño.
    for row in String(decoding: result.stdout, as: UTF8.self).matches(of: #/(?m)^ *(\d+)\*? +(\d+)([BKMG])[+-]? *$/#) {
        // Sin ruta, el proceso ha terminado desde la lectura (o es el núcleo, que ya cuenta como memoria fija).
        guard let pid = pid_t(row.1), let amount = Int64(row.2), let path = executablePath(pid) else { continue }
        let unit: Int64 = switch row.3 { case "G": 1 << 30; case "M": 1 << 20; case "K": 1 << 10; default: 1 }
        // Un servicio de macOS cuenta en quien lo usa: el descodificador de vídeo, en la app que reproduce.
        let name = appName(path) ?? executablePath(responsible(pid)).map { appName($0) ?? lastComponent($0) } ?? lastComponent(path)
        totals[name, default: (0, 0)].bytes += amount * unit
        totals[name, default: (0, 0)].processes += 1
    }
    guard !totals.isEmpty else { throw ProbeError("top no da la memoria de ningún proceso") }
    return totals.map { AppMemory(name: $0.key, bytes: $0.value.bytes, processes: $0.value.processes) }
        .sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
}

private func executablePath(_ pid: pid_t) -> String? {
    var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
}

/// La app de fuera: las auxiliares van dentro de ella.
private func appName(_ path: String) -> String? {
    path.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
}

private func lastComponent(_ path: String) -> String { (path as NSString).lastPathComponent }

/// Una app que ha subido al menos 1 GB y ocupa el doble o más.
struct MemoryGrowth {
    let name: String
    let from, to: Int64
    let since: Date
}

/// Lo medido por la barra de menús en las últimas 24 h, sin lo anterior al arranque.
struct AppMemoryLog {
    static let secondsBetweenSamples = 600.0

    struct Sample: Codable {
        let date: Date
        /// Bytes por app; solo las que pasan de 100 MB.
        let apps: [String: Int64]
    }

    private let file: URL
    private(set) var samples: [Sample]

    init(baseDir: URL) throws {
        file = baseDir.appendingPathComponent("memoria-apps.json")
        let boot = Date(timeIntervalSince1970: Double(try sysctlStruct("kern.boottime", as: timeval.self).tv_sec))
        let start = max(boot, .now - 86_400)
        // Si falta o está dañado se empieza de cero: es un historial de un día.
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? []
        samples = saved.filter { $0.date > start }
    }

    /// Si la barra está midiendo: la última medición es de hace poco.
    var isCurrent: Bool { samples.last.map { $0.date > .now - 2.5 * Self.secondsBetweenSamples } ?? false }

    mutating func add(_ apps: [AppMemory]) throws {
        let large = apps.filter { $0.bytes >= 100 << 20 }.map { ($0.name, $0.bytes) }
        samples.append(Sample(date: .now, apps: Dictionary(uniqueKeysWithValues: large)))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(samples).write(to: file, options: .atomic)
    }

    /// Cada app se compara consigo misma desde que está abierta, sin su primera medición: al abrirse, todas crecen.
    func growth(of apps: [AppMemory]) -> [MemoryGrowth] {
        apps.compactMap { app in
            let open = samples.reversed().prefix { $0.apps[app.name] != nil }
            guard let first = open.dropLast().last, let from = first.apps[app.name],
                  app.bytes - from >= 1 << 30, app.bytes >= 2 * from else { return nil }
            return MemoryGrowth(name: app.name, from: from, to: app.bytes, since: first.date)
        }
    }
}
