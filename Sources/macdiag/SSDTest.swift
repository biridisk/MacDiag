import Foundation

// Prueba del SSD (fase 3, opcional). Escribe un archivo temporal de 1 GB en resultados/ del disco interno, lo lee
// entero y después lee 4 KiB al azar durante 10 s, todo con F_NOCACHE (sin la caché de macOS) y verificando cada
// lectura; al acabar lo borra, también tras un aborto. Es la única escritura del proyecto aparte de los resultados.
// El SMART se lee antes y después: los errores no deben subir. Solo se cronometran las llamadas
// de E/S, no el relleno ni la verificación de los datos.

private let fileBytes = 1 << 30
private let blockBytes = 8 << 20
private let randomBytes = 4096
private let randomSeconds = 10.0
private let minFreeBytes: Int64 = 20 << 30
private let tempPath = "resultados/.macdiag-ssd.tmp"
private let maxReportedErrors = 8

/// Contenido de la palabra `index` del archivo: incompresible y comprobable sin guardarlo.
private func fill(_ buffer: UnsafeMutableRawPointer, bytes: Int, fileOffset: Int) {
    let words = buffer.bindMemory(to: UInt64.self, capacity: bytes / 8)
    let first = fileOffset / 8
    for i in 0..<bytes / 8 { words[i] = splitMix(UInt64(first + i)) }
}

/// Desplazamientos (en bytes, dentro del archivo) de las palabras que no coinciden.
private func mismatches(_ buffer: UnsafeMutableRawPointer, bytes: Int, fileOffset: Int) -> [Int] {
    let words = buffer.bindMemory(to: UInt64.self, capacity: bytes / 8)
    let first = fileOffset / 8
    return (0..<bytes / 8).filter { words[$0] != splitMix(UInt64(first + $0)) }.map { fileOffset + $0 * 8 }
}

/// Ejecuta una llamada de E/S que debe mover `bytes` y devuelve los nanosegundos que ha tardado.
private func timedIO(_ name: String, bytes: Int, _ call: () -> Int) throws -> UInt64 {
    let start = DispatchTime.now().uptimeNanoseconds
    let moved = call()
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    if moved < 0 { throw ProbeError("\(name): \(String(cString: strerror(errno)))") }
    if moved != bytes { throw ProbeError("\(name): \(moved) de \(bytes) bytes") }
    return elapsed
}

struct SSDTest: TestResult {
    var schemaVersion = 1
    let startedAt: Date
    let system: SystemInfo
    let fileBytes: Int
    /// MB/s (10⁶ bytes), con F_FULLFSYNC incluido en la escritura. nil si la fase no llegó a acabar.
    let sequentialWriteMBps: Double?
    let sequentialReadMBps: Double?
    let randomReads: Int
    let randomReadMedianUs: Double?
    let randomReadP99Us: Double?
    let randomReadMaxUs: Double?
    let verificationErrors: Int
    /// Primeros desplazamientos del archivo con datos distintos de los escritos.
    let errorOffsets: [Int]
    let abortCause: AbortCause?
    let abortReason: String?
    let problems: [String]
    let smartBefore: Section<SSD>
    let smartAfter: Section<SSD>
    let ticks: [Tick]
}

private struct Measurements {
    var writeMBps: Double?
    var readMBps: Double?
    var latenciesNs: [UInt64] = []
    var errorCount = 0
    var errorOffsets: [Int] = []

    mutating func record(_ offsets: [Int]) {
        errorCount += offsets.count
        errorOffsets += offsets.prefix(maxReportedErrors - errorOffsets.count)
    }
}

/// Las tres fases sobre el archivo abierto. Lanza ante un fallo de E/S; un aborto solo corta la fase en curso.
private func measure(fd: Int32, session: TestSession, into m: inout Measurements) throws {
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: blockBytes, alignment: 16384)
    defer { buffer.deallocate() }
    let blocks = fileBytes / blockBytes
    let abort = session.abort

    session.step = "escritura"
    var nanos: UInt64 = 0
    for block in 0..<blocks {
        if abort.reason != nil { return }
        fill(buffer, bytes: blockBytes, fileOffset: block * blockBytes)
        nanos += try timedIO("pwrite", bytes: blockBytes) { pwrite(fd, buffer, blockBytes, off_t(block * blockBytes)) }
    }
    nanos += try timedIO("F_FULLFSYNC", bytes: 0) { Int(fcntl(fd, F_FULLFSYNC)) }
    m.writeMBps = Double(fileBytes) / Double(nanos) * 1e3

    session.step = "lectura"
    nanos = 0
    for block in 0..<blocks {
        if abort.reason != nil { return }
        nanos += try timedIO("pread", bytes: blockBytes) { pread(fd, buffer, blockBytes, off_t(block * blockBytes)) }
        m.record(mismatches(buffer, bytes: blockBytes, fileOffset: block * blockBytes))
    }
    m.readMBps = Double(fileBytes) / Double(nanos) * 1e3

    session.step = "aleatoria"
    let deadline = Date().addingTimeInterval(randomSeconds)
    while Date() < deadline, abort.reason == nil {
        let offset = Int.random(in: 0..<fileBytes / randomBytes) * randomBytes
        m.latenciesNs.append(try timedIO("pread 4 KiB", bytes: randomBytes) {
            pread(fd, buffer, randomBytes, off_t(offset))
        })
        m.record(mismatches(buffer, bytes: randomBytes, fileOffset: offset))
    }
}

/// Errores del SMART que no deben subir con la prueba.
private let smartErrorKeys = ["media_errors", "num_err_log_entries", "critical_warning"]

/// El disco interno con sitio de sobra, y sin restos de una prueba cortada con `kill -9`.
private func prepareFolder(_ temp: URL, _ session: TestSession) throws {
    let volume = try temp.deletingLastPathComponent().resourceValues(forKeys: [
        .volumeIsInternalKey, .volumeAvailableCapacityForImportantUsageKey,
    ])
    guard volume.volumeIsInternal == true else {
        throw Unavailable(reason: "no se empieza: resultados/ no está en el disco interno")
    }
    guard let free = volume.volumeAvailableCapacityForImportantUsage, free >= minFreeBytes else {
        throw Unavailable(reason: "no se empieza: quedan menos de \(minFreeBytes >> 30) GB libres")
    }
    if unlink(temp.path) == 0 {
        session.problems.append("se ha borrado \(tempPath), que quedó de una prueba anterior cortada")
    } else if errno != ENOENT {
        throw ProbeError("no se puede borrar \(tempPath), de una prueba anterior: \(String(cString: strerror(errno)))")
    }
}

func ssdTest(_ session: TestSession) throws -> ExitCode {
    let temp = session.context.baseDir.appendingPathComponent(tempPath)
    guard session.confirm(duration: 0) else { return .cancelled }
    try prepareFolder(temp, session)
    let smartBefore = probe("smartctl -j -i -H -A disk0") { try readSSD() }
    session.removeOnExit(temp)
    let fd = open(temp.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ProbeError("no se puede crear \(tempPath): \(String(cString: strerror(errno)))") }
    session.begin()
    var m = Measurements()
    do {
        guard fcntl(fd, F_NOCACHE, 1) == 0 else { throw ProbeError("F_NOCACHE: \(String(cString: strerror(errno)))") }
        print("  en marcha…")
        try measure(fd: fd, session: session, into: &m)
    } catch {
        session.abort.set(.loadFailure, "el SSD ha fallado: \(describe(error))")
    }
    if close(fd) != 0 { session.problems.append("close: \(String(cString: strerror(errno)))") }
    // Ya, y no solo al salir: si no se puede borrar, que conste en el resultado.
    if unlink(temp.path) != 0 {
        session.problems.append("no se pudo borrar \(tempPath): \(String(cString: strerror(errno)))")
    }
    let ticks = session.end()

    let smartAfter = probe("smartctl -j -i -H -A disk0") { try readSSD() }
    if let before = smartBefore.data?.health, let after = smartAfter.data?.health {
        for key in smartErrorKeys where (after[key] ?? 0) > (before[key] ?? 0) {
            session.problems.append("SMART: \(key) ha pasado de \(before[key] ?? 0) a \(after[key] ?? 0)")
        }
    } else {
        let reasons = [smartBefore.reason, smartAfter.reason].compactMap { $0 }.joined(separator: "; ")
        session.problems.append("sin SMART antes y después, no se comparan los errores del SSD: \(reasons)")
    }

    let sorted = m.latenciesNs.sorted()
    func percentileUs(_ p: Double) -> Double? {
        sorted.isEmpty ? nil : Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]) / 1e3
    }
    let test = SSDTest(startedAt: session.startedAt, system: session.system, fileBytes: fileBytes,
                       sequentialWriteMBps: m.writeMBps, sequentialReadMBps: m.readMBps,
                       randomReads: sorted.count, randomReadMedianUs: percentileUs(0.5),
                       randomReadP99Us: percentileUs(0.99), randomReadMaxUs: sorted.last.map { Double($0) / 1e3 },
                       verificationErrors: m.errorCount, errorOffsets: m.errorOffsets,
                       abortCause: session.abort.reason?.cause, abortReason: session.redactedAbort,
                       problems: session.redactedProblems, smartBefore: smartBefore, smartAfter: smartAfter, ticks: ticks)
    printSection("Resultado", [
        ("Escritura", "\(num(m.writeMBps)) MB/s"), ("Lectura", "\(num(m.readMBps)) MB/s"),
        ("Errores de datos", "\(m.errorCount)"),
    ])
    printSection("Lecturas sueltas de 4 KiB", [
        ("Lecturas", "\(sorted.count)"), ("Mediana", "\(num(test.randomReadMedianUs)) µs"),
        ("Percentil 99", "\(num(test.randomReadP99Us)) µs"),
    ])
    printSection("Temperatura", [
        ("Máxima del chip", "\(num(ticks.compactMap(\.socDieMaxC).max(), 1)) °C"),
        ("SSD al acabar", "\(num(smartAfter.data?.health["temperature"].map(Double.init))) °C"),
    ])
    return session.finish(test, failures: countedErrors(m.errorCount, "de datos"))
}
