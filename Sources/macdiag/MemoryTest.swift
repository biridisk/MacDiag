import Foundation

// Prueba de memoria (fase 3, regla 7). Reserva como mucho la mitad de la memoria libre (páginas libres, que
// ya incluyen las especulativas, e inactivas) en bloques de 256 MB, con un hilo por núcleo (`MemoryLoad`). En cada
// pasada, cada hilo escribe un patrón en todos sus bloques y después los relee: son mucho mayores que las
// cachés, así que lo leído viene de la memoria. Se para si la presión de memoria pasa de «normal» y con las
// mismas condiciones que la prueba de estrés (`Monitor`). No controla direcciones físicas: macOS decide qué
// páginas entrega.

private let chunkBytes = 256 << 20
private let wordsPerChunk = chunkBytes / MemoryLayout<UInt64>.stride
private let maxReportedErrors = 32

enum MemoryPattern: String, Codable, CaseIterable {
    /// Cada palabra guarda su índice: delata direcciones que se pisan entre sí.
    case address = "direccion"
    case walkingOnes = "unos_andantes"
    /// Incompresible: macOS no puede comprimir estos bloques.
    case random = "aleatorio"
}

/// Mezcla de SplitMix64: números pseudoaleatorios sin estado, incompresibles y repetibles.
func splitMix(_ x: UInt64) -> UInt64 {
    var z = x &+ 0x9E37_79B9_7F4A_7C15
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
}

/// Valor de la palabra `index` en la pasada `pass`. Los patrones se turnan y, en la vuelta siguiente, se escribe
/// su complemento, para que cada bit pase por 0 y por 1.
@inline(__always)
private func expected(pass: Int, index: UInt64) -> UInt64 {
    let pattern = MemoryPattern.allCases[pass % MemoryPattern.allCases.count]
    let value: UInt64
    switch pattern {
    case .address: value = index
    case .walkingOnes: value = 1 << (index & 63)
    case .random: value = splitMix(index)
    }
    return (pass / MemoryPattern.allCases.count) % 2 == 0 ? value : ~value
}

struct MemoryError: Codable {
    let pass: Int
    let pattern: MemoryPattern
    /// Desde el principio de la memoria de la prueba (direcciones virtuales, no físicas).
    let byteOffset: Int
    let expected: String
    let found: String
    let flippedBits: Int
}

struct MemoryWorkerResult: Codable {
    let chunks: Int
    /// Pasadas completas: escritas y verificadas en todos los bloques del hilo.
    let passes: Int
    let errorCount: Int
    let errors: [MemoryError]
}

struct MemoryTest: TestResult {
    var schemaVersion = 1
    let startedAt: Date
    let system: SystemInfo
    let plannedSeconds: Int
    let seconds: Double
    let freeBytesAtStart: UInt64
    let testedBytes: Int
    let threads: Int
    /// Escritura más lectura, en GB/s (10⁹ bytes).
    let throughputGBps: Double
    let errorCount: Int
    /// Presiones de memoria vistas durante la prueba, en orden de aparición.
    let pressures: [String]
    let abortCause: AbortCause?
    let abortReason: String?
    let problems: [String]
    let memoryBefore: MemoryState
    let memoryAfter: MemoryState?
    let workers: [MemoryWorkerResult]
    let ticks: [Tick]
}

/// Escribe y verifica sus bloques hasta que `stop` diga basta. Al parar, la pasada en curso se corta y no cuenta.
private func memoryWorker(region: UnsafeMutablePointer<UInt64>, chunks mine: [Int],
                          stop: () -> Bool) -> MemoryWorkerResult {
    var passes = 0, errorCount = 0
    var errors: [MemoryError] = []
    passes: while !stop() {
        for chunk in mine {
            if stop() { break passes }
            for i in chunk * wordsPerChunk..<(chunk + 1) * wordsPerChunk {
                region[i] = expected(pass: passes, index: UInt64(i))
            }
        }
        for chunk in mine {
            if stop() { break passes }
            for i in chunk * wordsPerChunk..<(chunk + 1) * wordsPerChunk {
                let want = expected(pass: passes, index: UInt64(i))
                let found = region[i]
                guard found != want else { continue }
                errorCount += 1
                if errors.count < maxReportedErrors {
                    errors.append(MemoryError(
                        pass: passes, pattern: MemoryPattern.allCases[passes % MemoryPattern.allCases.count],
                        byteOffset: i * MemoryLayout<UInt64>.stride,
                        expected: String(format: "%016llx", want), found: String(format: "%016llx", found),
                        flippedBits: (want ^ found).nonzeroBitCount))
                }
            }
        }
        passes += 1
    }
    return MemoryWorkerResult(chunks: mine.count, passes: passes, errorCount: errorCount, errors: errors)
}

/// Bloques de 256 MB repartidos entre un hilo por núcleo. Un error de memoria no aborta: se cuenta y se sigue.
/// macOS no entrega páginas hasta que se escriben: la memoria se ocupa durante la primera pasada. Todo vive en
/// este proceso: si muere, la memoria se libera con él.
final class MemoryLoad: VerifiedLoad {
    let kind = LoadKind.memory
    let threads: Int
    let qos = QualityOfService.userInitiated
    let chunkCount: Int
    var bytes: Int { chunkCount * chunkBytes }
    private let region: UnsafeMutablePointer<UInt64>
    private let lock = NSLock()
    private var results: [MemoryWorkerResult] = []

    /// `fraction` de la memoria libre (páginas libres e inactivas: lo que macOS recupera sin comprimir ni paginar).
    init(fractionOfFree fraction: Double, memory: MemoryState) throws {
        let free = Double((memory.freePages + memory.inactivePages) * UInt64(memory.pageSizeBytes))
        chunkCount = Int(free * fraction) / chunkBytes
        guard chunkCount > 0 else { throw Unavailable(reason: "no se empieza: solo hay \(Int(free) >> 20) MB libres") }
        threads = min(ProcessInfo.processInfo.activeProcessorCount, chunkCount)
        let regionBytes = chunkCount * chunkBytes
        guard let mapping = mmap(nil, regionBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              mapping != MAP_FAILED else {
            throw ProbeError("no se puede reservar la memoria: mmap: \(String(cString: strerror(errno)))")
        }
        region = mapping.bindMemory(to: UInt64.self, capacity: regionBytes / 8)
    }

    deinit { munmap(region, bytes) }

    func work(worker: Int, abort: Abort, stop: () -> Bool) -> (units: Int, mismatches: Int, errors: [String]) {
        let mine = Array(stride(from: worker, to: chunkCount, by: threads))
        let result = memoryWorker(region: region, chunks: mine, stop: stop)
        lock.withLock { results.append(result) }
        let details = result.errors.prefix(3).map {
            "memoria: +\($0.byteOffset) esperado \($0.expected), leído \($0.found)"
        }
        return (result.passes, result.errorCount, details)
    }

    /// El detalle de cada hilo desde la última llamada, y lo vacía.
    func takeResults() -> [MemoryWorkerResult] {
        lock.withLock {
            defer { results = [] }
            return results
        }
    }
}

func memoryTest(_ session: TestSession, seconds plannedSeconds: Int) throws -> ExitCode {
    let before = session.memory
    let load = try MemoryLoad(fractionOfFree: 0.5, memory: before)
    guard session.confirm(duration: plannedSeconds) else { return .cancelled }
    session.begin()
    session.step = "memoria"
    print("  en marcha con \(load.bytes >> 20) MB y \(load.threads) hilos…")
    let deadline = session.startedAt.addingTimeInterval(Double(plannedSeconds))
    _ = LoadRun([load], until: deadline, abort: session.abort).join()
    let seconds = Date().timeIntervalSince(session.startedAt)
    let workers = load.takeResults()
    let ticks = session.end()

    let after: MemoryState?
    do { after = try readMemory() } catch {
        after = nil
        session.problems.append("no se pudo leer la memoria al acabar: \(describe(error))")
    }
    if let after, after.swapouts > before.swapouts {
        session.problems.append("macOS ha paginado a disco \(after.swapouts - before.swapouts) páginas durante la prueba")
    }
    let idle = workers.filter { $0.passes == 0 }.count
    if idle > 0 { session.problems.append("\(idle) hilos no completaron ninguna pasada: sus bloques quedan sin probar") }

    var pressures = [before.pressure]
    for pressure in ticks.compactMap(\.memoryPressure) where !pressures.contains(pressure) { pressures.append(pressure) }
    let errorCount = workers.map(\.errorCount).reduce(0, +)
    let verifiedBytes = workers.map { $0.passes * $0.chunks * chunkBytes }.reduce(0, +)
    let test = MemoryTest(
        startedAt: session.startedAt, system: session.system, plannedSeconds: plannedSeconds, seconds: seconds,
        freeBytesAtStart: (before.freePages + before.inactivePages) * UInt64(before.pageSizeBytes),
        testedBytes: load.bytes, threads: load.threads, throughputGBps: Double(2 * verifiedBytes) / seconds / 1e9,
        errorCount: errorCount, pressures: pressures, abortCause: session.abort.reason?.cause,
        abortReason: session.redactedAbort, problems: session.redactedProblems, memoryBefore: before,
        memoryAfter: after, workers: workers, ticks: ticks)
    let passes = workers.map(\.passes)
    printSection("Resultado", [
        ("Memoria probada", "\(load.bytes >> 20) MB"), ("Pasadas por hilo", "\(passes.min() ?? 0)–\(passes.max() ?? 0)"),
        ("Datos verificados", "\(verifiedBytes >> 30) GB"), ("Velocidad", "\(num(test.throughputGBps, 1)) GB/s"),
        ("Errores", "\(errorCount)"), ("Presión de memoria", pressures.joined(separator: " → ")),
        ("Temperatura máxima", "\(num(ticks.compactMap(\.socDieMaxC).max(), 1)) °C"),
    ])
    return session.finish(test, failures: countedErrors(errorCount, "de memoria"))
}
