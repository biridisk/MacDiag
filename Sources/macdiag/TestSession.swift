import Foundation

// Lo que toda prueba activa hace igual: comprobar que es seguro empezar, impedir que haya dos a la vez, atender a
// las señales, no dejar dormir al Mac, vigilar cada segundo, limpiar y guardar. Cada prueba solo pone sus cargas.

/// Las pruebas. El nombre es a la vez la opción (`--estres`) y el prefijo de su archivo en resultados/.
/// De la más larga a la más corta (con su duración por defecto): así las enseña la app.
enum TestKind: String, CaseIterable {
    case stability = "estabilidad"
    case stress = "estres"
    case memory = "memoria"
    case ane
    case ssd

    /// Duración admitida y por defecto: segundos, o minutos en la estabilidad. nil si no se elige.
    var duration: (range: ClosedRange<Int>, fallback: Int)? {
        switch self {
        case .stress: (30...600, 300)
        case .memory: (30...600, 120)
        case .ssd: nil
        case .ane: (30...600, 60)
        case .stability: (10...120, 30)
        }
    }

    /// Las que ocupan memoria: solo corren con la presión de memoria en «normal».
    var watchesMemory: Bool { self == .memory || self == .stability }
}

enum ExitCode: Int32 {
    case ok = 0
    /// La prueba encontró errores o tuvo problemas.
    case problems = 1
    case usage = 2
    /// No se cumplen las condiciones o falló la preparación: no se ha cargado nada.
    case notStarted = 3
    /// Se paró por seguridad.
    case aborted = 4
    case cancelled = 130
}

// MARK: Aborto

enum AbortCause: String, Codable {
    case cancelled = "cancelada"
    /// Cargador, batería, memoria o reposo del Mac.
    case conditions = "condiciones"
    /// No se podía seguir vigilando la temperatura o la presión térmica.
    case blind = "sin_vigilancia"
    case thermal = "termica"
    case loadFailure = "fallo_de_carga"
    case miscalculation = "error_de_calculo"
}

struct AbortReason {
    let cause: AbortCause
    let text: String
}

/// Motivo de aborto compartido entre hilos: el primero que llega se queda. Tras `close` ya no admite ninguno.
final class Abort: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AbortReason?
    private var closed = false

    var reason: AbortReason? { lock.withLock { stored } }
    /// false si la medición ya había acabado.
    @discardableResult
    func set(_ cause: AbortCause, _ text: String) -> Bool {
        lock.withLock {
            if stored == nil, !closed { stored = AbortReason(cause: cause, text: text) }
            return !closed
        }
    }
    func close() { lock.withLock { closed = true } }
}

// MARK: Resultado

/// Lo común a los archivos de todas las pruebas. Los mismos tipos se escriben y se leen: un campo nuevo tiene que
/// ser opcional para que se sigan leyendo los archivos anteriores.
protocol TestResult: Codable {
    var startedAt: Date { get }
    /// nil en los archivos anteriores al 18-dic-2026, que solo guardaban el texto (todos, cancelados a mano).
    var abortCause: AbortCause? { get }
    var abortReason: String? { get }
    /// Lo que no salió bien o falta en el resultado; también se muestra al acabar.
    var problems: [String] { get }
    var ticks: [Tick] { get }
}

// MARK: Sesión

struct TestContext {
    let baseDir: URL
    let identity: Identity
    /// La app pregunta antes con su propio botón y pasa --si.
    let assumeYes: Bool
}

final class TestSession: @unchecked Sendable {
    let kind: TestKind
    let context: TestContext
    let system: SystemInfo
    let power: PowerState
    let memory: MemoryState
    let abort = Abort()
    private(set) var startedAt = Date()
    var problems: [String] = []

    private let lock = NSLock()
    private let cleanupLock = NSLock()
    private var cleanups: [() -> String?] = []
    private var measuring = false
    private var cancelled = false
    private var sources: [any DispatchSourceProtocol] = []
    private var activity: (any NSObjectProtocol)?
    private var monitor: Monitor?

    /// Lanza si no es seguro empezar. Desde aquí una señal limpia lo registrado con `onExit`.
    init(_ kind: TestKind, _ context: TestContext) throws {
        guard optimizedBuild else {
            throw Unavailable(reason: "las pruebas necesitan la compilación optimizada: swift build -c release")
        }
        self.kind = kind
        self.context = context
        system = try readSystem()
        power = try readPower()
        memory = try readMemory()
        watchSignals()
        if let problem = safetyProblem(power, thermalAllowed: ["nominal"]) {
            throw Unavailable(reason: "no se empieza: \(problem.text)")
        }
        if kind.watchesMemory, memory.pressure != "normal" {
            throw Unavailable(reason: "no se empieza: presión de memoria \(memory.pressure)")
        }
        guard try readTemperatures().socDieMaxC != nil else {
            throw Unavailable(reason: "no se empieza: este equipo no da la temperatura del die, que hay que vigilar")
        }
        try lockResults()
    }

    /// Un candado sobre la propia carpeta resultados/: no deja archivos y desaparece con el proceso.
    private func lockResults() throws {
        let dir = context.baseDir.appendingPathComponent("resultados")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = try lockDirectory(dir)
        onExit {
            close(fd)
            return nil
        }
    }

    // MARK: Cancelación y limpieza

    /// Ctrl-C, `Process.interrupt()` o `terminate()` de la app, cerrar la terminal, o la muerte del proceso padre.
    private func watchSignals() {
        for (number, name) in [(SIGINT, "a mano"), (SIGTERM, "por SIGTERM"), (SIGHUP, "al cerrar la terminal")] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.cancel(name) }
            source.resume()
            sources.append(source)
        }
        let parent = getppid()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 1, repeating: 1)
        var orphaned = false
        timer.setEventHandler { [weak self] in
            self?.checkMonitor()
            guard !orphaned, getppid() != parent else { return }
            orphaned = true
            self?.cancel("al cerrarse el programa que la lanzó")
        }
        timer.resume()
        sources.append(timer)
    }

    /// El monitor es un hilo que podría quedarse colgado leyendo un sensor: sin él no se sigue con carga.
    private func checkMonitor() {
        guard lock.withLock({ measuring }), let age = monitor?.secondsSinceLastTick, age > 10 else { return }
        abort.set(.blind, "la vigilancia lleva \(num(age)) s sin responder")
    }

    /// Midiendo, la primera vez aborta la carga y se guarda lo hecho. Antes de empezar, o la segunda vez, limpia y
    /// sale sin guardar.
    private func cancel(_ how: String) {
        let exitNow = lock.withLock {
            defer { cancelled = true }
            return cancelled || !measuring
        }
        guard exitNow else {
            if !abort.set(.cancelled, "cancelada \(how)") { print("Guardando el resultado; otra señal sale sin guardar.") }
            return
        }
        killRunningCommands()
        _ = cleanUp()
        fflush(stdout)
        _exit(ExitCode.cancelled.rawValue)  // `exit` no admite que el hilo principal también esté saliendo
    }

    /// Registra cómo deshacer algo, antes de crearlo: se ejecuta al acabar, también tras un error o una señal.
    /// Devuelve el problema si no pudo.
    func onExit(_ body: @escaping () -> String?) { lock.withLock { cleanups.append(body) } }

    /// Borra `url` al acabar, si existe.
    func removeOnExit(_ url: URL) {
        onExit {
            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile { return nil } catch {
                return "no se pudo borrar \(url.lastPathComponent), bórralo a mano: \(describe(error))"
            }
            return nil
        }
    }

    /// true si todo quedó limpio. Con la limpieza en marcha en otro hilo, espera a que acabe.
    func cleanUp() -> Bool {
        cleanupLock.lock()
        defer { cleanupLock.unlock() }
        let pending = lock.withLock {
            defer { cleanups = [] }
            return cleanups
        }
        let failures = pending.reversed().compactMap { $0() }
        failures.forEach { printReason(context.identity.redact($0)) }
        return failures.isEmpty
    }

    // MARK: Medición

    /// Pregunta antes de cargar el equipo, tras explicar la prueba.
    func confirm(duration: Int) -> Bool {
        if context.assumeYes { return true }
        print(kind.explanation(duration))
        print("Ctrl-C la para y guarda lo hecho; un segundo Ctrl-C sale sin guardar.")
        print("¿Empezar? Escribe s y pulsa Intro: ", terminator: "")
        fflush(stdout)
        guard readLine()?.lowercased() == "s" else {
            print("No se empieza.")
            return false
        }
        return true
    }

    /// Empieza a medir: fija la hora de inicio, vigila cada segundo y no deja que el Mac se duerma solo.
    func begin(keepSensors: Bool = true) {
        startedAt = Date()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "prueba de macdiag en marcha")
        monitor = Monitor(startedAt: startedAt, abort: abort, watchMemory: kind.watchesMemory, keepSensors: keepSensors)
        lock.withLock { measuring = true }
    }

    var step: String {
        get { monitor?.step ?? "" }
        set { monitor?.step = newValue }
    }

    /// Lo leído hasta ahora, sin parar.
    var ticks: [Tick] { monitor?.current ?? [] }

    /// Acaba la medición: lo que pase después (desenchufar, cancelar) ya no es un aborto.
    func end() -> [Tick] {
        abort.close()
        let ticks = monitor?.finish() ?? []
        let blind = ticks.filter { $0.temperatureError != nil }
        if let first = blind.first?.temperatureError {
            problems.append("\(blind.count) de \(ticks.count) s sin temperaturas (\(first))")
        }
        if !context.identity.unchecked.isEmpty {
            problems.append("sin comprobar en el resultado: \(context.identity.unchecked.joined(separator: ", "))")
        }
        return ticks
    }

    // MARK: Guardado

    var output: String { "resultados/\(kind.rawValue)-\(fileStamp(startedAt)).json" }
    var redactedProblems: [String] { problems.map(context.identity.redact) }
    var redactedAbort: String? { abort.reason.map { context.identity.redact($0.text) } }

    func save(_ result: some TestResult) throws {
        try saveJSON(result, as: output, baseDir: context.baseDir, identity: context.identity)
    }

    /// Guarda el resultado, cuenta cómo ha ido y devuelve el código de salida. `failures`: los errores que ha encontrado.
    func finish(_ result: some TestResult, failures: [String]) -> ExitCode {
        do { try save(result) } catch {
            printReason("No se guarda el resultado: \(context.identity.redact(describe(error)))")
            return .problems
        }
        print("\nGuardado en \(output)")
        (failures + result.problems + [result.abortReason].compactMap { $0 }).forEach(printReason)
        switch abort.reason?.cause {
        case .cancelled: return .cancelled
        case .conditions, .blind, .thermal: return .aborted
        case .loadFailure, .miscalculation: return .problems
        case nil: return failures.isEmpty && result.problems.isEmpty ? .ok : .problems
        }
    }
}

/// Reserva resultados/ mientras el descriptor siga abierto: una sola prueba, o limpieza, a la vez.
func lockDirectory(_ dir: URL) throws -> Int32 {
    let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw ProbeError("no se puede abrir resultados/: \(String(cString: strerror(errno)))") }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        throw Unavailable(reason: "hay otra prueba de MacDiag en marcha")
    }
    return fd
}

/// Ejecuta una prueba y limpia lo que deje, acabe como acabe.
func runTest(_ kind: TestKind, _ context: TestContext, _ body: (TestSession) throws -> ExitCode) -> ExitCode {
    func notStarted(_ error: Error) -> ExitCode {
        printReason(context.identity.redact(error is Unavailable ? describe(error) : "No se puede empezar: \(describe(error))"))
        return .notStarted
    }
    let session: TestSession
    do { session = try TestSession(kind, context) } catch { return notStarted(error) }
    var code: ExitCode
    do { code = try body(session) } catch { code = notStarted(error) }
    if !session.cleanUp(), code == .ok { code = .problems }
    return code
}

#if DEBUG
private let optimizedBuild = false
#else
private let optimizedBuild = true
#endif
