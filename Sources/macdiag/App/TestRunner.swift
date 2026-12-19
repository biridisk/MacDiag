import Foundation
import Observation

/// Lanza este mismo ejecutable como herramienta y recoge su salida. Solo una ejecución a la vez.
@MainActor @Observable
final class TestRunner {
    enum Job: Equatable {
        case test(TestKind, duration: Int)
        case report(readReports: Bool)

        var title: String {
            switch self {
            case .test(let kind, _): kind.title
            case .report: "Informe"
            }
        }

        var arguments: [String] {
            switch self {
            case .test(let kind, let duration):
                ["--si", "--" + kind.rawValue] + (kind.duration == nil ? [] : [String(duration)])
                    + (kind == .stress ? ["--admin"] : [])
            case .report(let readReports): ["--informe"] + (readReports ? ["--leer-informes"] : [])
            }
        }

        /// Lo que dura, en segundos, sin contar la preparación.
        var estimatedSeconds: Int {
            switch self {
            case .test(let kind, let duration): kind.totalSeconds(duration)
            case .report: 20
            }
        }
    }

    let resultsDir = defaultDataDir.appendingPathComponent("resultados")
    private(set) var job: Job?
    private(set) var isRunning = false
    private(set) var stopping = false
    private(set) var lines: [String] = []
    /// El último paso anunciado, sin contar las pausas: «Núcleos P (45 s)».
    var currentStep: String? {
        lines.last { $0.contains(stepMark) && !$0.contains(stepMark + "Pausa") }?.components(separatedBy: stepMark).last
    }
    private(set) var startedAt = Date()
    private(set) var outcome: Outcome?
    /// La duración elegida para cada prueba.
    var durations = Dictionary(uniqueKeysWithValues: TestKind.allCases.map { ($0, $0.duration?.fallback ?? 0) })
    @ObservationIgnored var onFinish: (() -> Void)?
    @ObservationIgnored private var process: Process?

    struct Outcome {
        let text: String
        /// Por qué, si no ha ido bien.
        var reasons: [String] = []
        var good = false
    }

    func start(_ job: Job) {
        guard !isRunning else { return }
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = job.arguments
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        self.job = job
        lines = []
        outcome = nil
        startedAt = Date()
        do { try process.run() } catch {
            outcome = Outcome(text: "No se pudo lanzar: \(error.localizedDescription)")
            return
        }
        self.process = process
        isRunning = true
        stopping = false
        let handle = output.fileHandleForReading
        Thread.detachNewThread {
            var pending = Data()
            while case let chunk = handle.availableData, !chunk.isEmpty {
                pending += chunk
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending = Data(pending[(newline + 1)...])
                    DispatchQueue.main.async { self.lines.append(line) }
                }
            }
            let rest = String(decoding: pending, as: UTF8.self)
            process.waitUntilExit()
            let status = process.terminationStatus, crashed = process.terminationReason == .uncaughtSignal
            DispatchQueue.main.async {
                if !rest.isEmpty { self.lines.append(rest) }
                self.finished(status, crashed: crashed)
            }
        }
    }

    /// La primera vez pide parar y guardar; la segunda, salir ya.
    func stop() {
        process?.interrupt()
        stopping = true
    }

    private func finished(_ status: Int32, crashed: Bool) {
        process = nil
        isRunning = false
        // Una parada tan temprana que el proceso aún no atendía señales también es una cancelación.
        let code = crashed ? (status == SIGINT ? .cancelled : nil) : ExitCode(rawValue: status)
        let isReport = if case .report = job { true } else { false }
        let reasons = lines.filter { $0.hasPrefix(reasonMark) }.map { String($0.dropFirst(reasonMark.count)) }
        outcome = switch code {
        case .ok: Outcome(text: isReport ? "Informe hecho" : "Terminada sin errores", good: true)
        case .problems: Outcome(text: "Con errores o problemas", reasons: reasons)
        case .notStarted: Outcome(text: "No ha empezado", reasons: reasons)
        case .aborted: Outcome(text: "Parada por seguridad", reasons: reasons)
        case .cancelled: Outcome(text: "Parada por ti")
        case .usage, nil: Outcome(text: "Ha fallado (\(crashed ? "señal" : "código") \(status))",
                                  reasons: lines.last { !$0.isEmpty }.map { [$0] } ?? [])
        }
        onFinish?()
    }
}

extension TestKind: Identifiable {
    var id: Self { self }

    var symbol: String {
        switch self {
        case .stress: "flame"
        case .memory: "memorychip"
        case .ssd: "internaldrive"
        case .ane: "brain"
        case .stability: "clock.arrow.circlepath"
        }
    }

    /// Duraciones que ofrece la app, en la unidad de `duration`.
    var choices: [Int] {
        switch self {
        case .stress: [30, 120, 300, 600]
        case .memory: [30, 60, 120, 300, 600]
        case .ssd: []
        case .ane: [30, 60, 120, 300]
        case .stability: [10, 20, 30, 60, 120]
        }
    }

    /// En el estrés solo se elige el tramo con todo a la vez: los demás pasos son fijos.
    func durationHelp(_ value: Int) -> String { self == .stress ? "\(clock(value)) con todo a la vez" : "" }
}
