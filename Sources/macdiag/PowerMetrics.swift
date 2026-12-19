import Foundation

struct CoreSample: Codable {
    let cpu: Int?
    let freqMhz: Double?
    let activePercent: Double?
}

/// Sin frecuencia ni actividad del clúster: en el M4 powermetrics las da siempre a 0 (también en su salida
/// de texto). Los datos fiables son los de cada núcleo.
struct ClusterSample: Codable {
    let name: String?
    let cores: [CoreSample]
}

struct PowerSample: Codable {
    let thermalPressure: String?
    let cpuMw: Double?
    let gpuMw: Double?
    let aneMw: Double?
    let combinedMw: Double?
    let gpuFreqMhz: Double?
    let gpuActivePercent: Double?
    let clusters: [ClusterSample]
}

/// Lee los valores de una muestra y apunta las claves que faltan.
private struct SampleReader {
    var missing = Set<String>()

    mutating func number(_ dict: [String: Any]?, _ path: String) -> Double? {
        let key = String(path.split(separator: ".").last!)
        guard let value = (dict?[key] as? NSNumber)?.doubleValue else {
            missing.insert(path)
            return nil
        }
        return value
    }

    mutating func text(_ dict: [String: Any]?, _ path: String) -> String? {
        let key = String(path.split(separator: ".").last!)
        guard let value = dict?[key] as? String else {
            missing.insert(path)
            return nil
        }
        return value
    }

    mutating func activePercent(_ dict: [String: Any]?, _ path: String) -> Double? {
        number(dict, path).map { (1 - $0) * 100 }
    }

    mutating func sample(_ plist: [String: Any]) -> PowerSample {
        let processor = plist["processor"] as? [String: Any]
        let gpu = plist["gpu"] as? [String: Any]
        let clusters = (processor?["clusters"] as? [[String: Any]] ?? []).map { cluster in
            ClusterSample(name: text(cluster, "processor.clusters.name"),
                          cores: (cluster["cpus"] as? [[String: Any]] ?? []).map { core in
                let active = activePercent(core, "processor.clusters.cpus.idle_ratio")
                let freq = number(core, "processor.clusters.cpus.freq_hz").map { $0 / 1_000_000 }
                // Un núcleo sin actividad en todo el intervalo no tiene frecuencia: powermetrics da 0.
                return CoreSample(cpu: number(core, "processor.clusters.cpus.cpu").map { Int($0) },
                                  freqMhz: active == 0 ? nil : freq,
                                  activePercent: active)
            })
        }
        if clusters.contains(where: { $0.cores.isEmpty }) { missing.insert("processor.clusters.cpus") }
        if clusters.isEmpty { missing.insert("processor.clusters") }
        return PowerSample(thermalPressure: text(plist, "thermal_pressure"),
                           cpuMw: number(processor, "processor.cpu_power"),
                           gpuMw: number(processor, "processor.gpu_power"),
                           aneMw: number(processor, "processor.ane_power"),
                           combinedMw: number(processor, "processor.combined_power"),
                           // Pese al nombre, powermetrics da `gpu.freq_hz` en MHz (338 en reposo).
                           gpuFreqMhz: number(gpu, "gpu.freq_hz"),
                           gpuActivePercent: activePercent(gpu, "gpu.idle_ratio"),
                           clusters: clusters)
    }
}

private let samplers = ["--samplers", "cpu_power,gpu_power,thermal"]

/// Cada muestra es un plist completo; powermetrics las separa con un byte nulo.
private func parseSample(_ chunk: Data, _ reader: inout SampleReader) throws -> PowerSample {
    guard let plist = try PropertyListSerialization.propertyList(from: chunk, format: nil) as? [String: Any] else {
        throw ProbeError("una muestra de powermetrics no es un diccionario")
    }
    return reader.sample(plist)
}

/// Lo que ejecuta root. Argumentos: archivo, PID de macdiag y muestras. `set -C` crea el archivo en exclusiva: no
/// sigue enlaces ni pisa nada. powermetrics se para solo cuando macdiag desaparece o borra el archivo.
private let rootScript = """
    set -C
    kill -0 "$2" || exit 1
    /usr/bin/powermetrics \(samplers.joined(separator: " ")) -i 1000 -n "$3" -f plist -b 0 > "$1" &
    while sleep 1; kill -0 $! && kill -0 "$2" && [ -e "$1" ]; do :; done
    kill $!
    """

/// Un solo powermetrics de root, una muestra por segundo, que escribe sin búfer en un archivo que se lee mientras
/// crece. Lo lanza `sudo -n` (en la terminal, tras «sudo -v») o, con `admin`, el diálogo de administrador de macOS
/// (la app no tiene terminal). Dura como mucho `seconds` muestras.
final class PowerMetricsStream {
    private let file: URL
    private var offset = 0
    private var reader = SampleReader()
    var missingKeys: [String] { reader.missing.sorted() }

    init(seconds: Int, file: URL, admin: Bool, session: TestSession) throws {
        self.file = file
        unlink(file.path)
        session.removeOnExit(file)
        let arguments = [rootScript, file.path, String(getpid()), String(seconds)]
        if admin {
            let script = """
                on run argv
                    do shell script "/bin/sh -c " & quoted form of (item 1 of argv) & " macdiag " & \
                quoted form of (item 2 of argv) & " " & (item 3 of argv) & " " & (item 4 of argv) & \
                " > /dev/null 2>&1 &" with prompt "MacDiag necesita leer la potencia y la presión térmica del chip." \
                with administrator privileges
                end run
                """
            let result = try run(["/usr/bin/osascript", "-e", script] + arguments, timeout: 300)
            if result.status != 0 {
                throw result.stderr.contains("-128")
                    ? Unavailable(reason: "cancelado en el diálogo de administrador")
                    : ProbeError("osascript salió con \(result.status): \(result.stderr.prefix(200))")
            }
        } else {
            guard try run(["/usr/bin/sudo", "-n", "-v"], timeout: 10).status == 0 else {
                throw Unavailable(reason: "sin permiso de sudo: ejecuta «sudo -v» en la misma terminal justo antes")
            }
            try spawnDetached(["/usr/bin/sudo", "-n", "/bin/sh", "-c", rootScript, "macdiag"] + arguments.dropFirst())
        }
        // Arranca en ~1,5 s; sin una muestra en 15 s no hay potencia que medir.
        let deadline = Date().addingTimeInterval(15)
        var failure = "archivo vacío"
        while true {
            do {
                let new = try newSamples()
                if !new.samples.isEmpty { break }
                if let error = new.errors.first { failure = error }
            } catch { failure = describe(error) }
            guard Date() < deadline else { throw ProbeError("powermetrics no da muestras en 15 s: \(failure)") }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Las muestras completas escritas desde la última llamada y los errores de las que no se entienden, que se
    /// saltan. La última puede no llevar aún su separador: cuenta si ya cierra el plist. Lanza si el archivo no está.
    func newSamples() throws -> (samples: [PowerSample], errors: [String]) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.readToEnd() ?? Data()
        var samples: [PowerSample] = []
        var errors: [String] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0)
            let chunk = data[start..<(end ?? data.endIndex)]
            let complete = end != nil
                || String(decoding: chunk.suffix(16), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    .hasSuffix("</plist>")
            guard complete else { break }
            if chunk.contains(where: { $0 > 0x20 }) {
                do { samples.append(try parseSample(Data(chunk), &reader)) } catch { errors.append(describe(error)) }
            }
            start = end.map { $0 + 1 } ?? data.endIndex
        }
        offset += start - data.startIndex
        return (samples, errors)
    }
}
