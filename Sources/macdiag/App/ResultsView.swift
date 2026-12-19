import Charts
import SwiftUI

/// Las pruebas guardadas y, de la elegida, su temperatura y su potencia en el tiempo.
struct ResultsView: View {
    let runner: TestRunner
    /// nil hasta la primera lectura: aún no se sabe si hay pruebas.
    @State private var list: Result<[ResultFile], ProbeError>?
    private var files: [ResultFile] { (try? list?.get()) ?? [] }
    /// Cada limpieza obliga a rehacer la lista.
    @State private var cleanings = 0
    @State private var selection: Set<ResultFile> = []
    /// La prueba que se enseña, si solo hay una elegida.
    private var selected: ResultFile? { selection.count == 1 ? selection.first : nil }
    @State private var cleaning: Cleaning?
    @State private var cleaningProblem: String?
    @State private var series: Result<RunSeries, ProbeError>?

    var body: some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(TestKind.allCases, id: \.self) { kind in
                    let tests = files.filter { $0.kind == kind }
                    if !tests.isEmpty {
                        SwiftUI.Section {
                            ForEach(tests) { test in
                                VStack(alignment: .leading) {
                                    Text(test.seconds.map(clock) ?? "Sin duración")
                                    Text(test.date.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .tag(test)
                            }
                        } header: { Label(kind.title, systemImage: kind.symbol) }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button(selection.count > 1 ? "Borrar \(selection.count)" : "Borrar") { cleaning = .tests(selection) }
                        .disabled(selection.isEmpty)
                    Button("Borrar todo") { cleaning = .everything }
                }
                .buttonStyle(PillButtonStyle(wide: true))
                .disabled(runner.isRunning)
                .help("Mueve resultados a la Papelera, después de preguntar")
                .padding(10)
                .background(.bar)
            }
            .frame(minWidth: 210, idealWidth: 220, maxWidth: 280)
            .contextMenu(forSelectionType: ResultFile.self) { clicked in
                if !clicked.isEmpty {
                    Button("Mover a la Papelera…") { cleaning = .tests(clicked) }.disabled(runner.isRunning)
                }
            }
            .onDeleteCommand { if !selection.isEmpty, !runner.isRunning { cleaning = .tests(selection) } }
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmationDialog(cleaning?.question ?? "", isPresented: Binding { cleaning != nil } set: { if !$0 { cleaning = nil } },
                            presenting: cleaning) { cleaning in
            Button("Mover a la Papelera", role: .destructive) { clean(cleaning) }
        } message: { Text($0.consequence) }
        .alert("No se ha limpiado todo", isPresented: Binding { cleaningProblem != nil } set: { if !$0 { cleaningProblem = nil } }) {
        } message: { Text(cleaningProblem ?? "") }
        .task(id: [runner.isRunning ? 1 : 0, cleanings]) { await reload() }
        .task(id: selected) {
            series = nil
            guard let selected else { return }
            let url = runner.resultsDir.appendingPathComponent(selected.name)
            let loaded = await Task.detached { () -> Result<RunSeries, ProbeError> in
                do { return .success(try RunSeries(selected.kind, url)) } catch {
                    return .failure(ProbeError(describe(error)))
                }
            }.value
            if !Task.isCancelled { series = loaded }
        }
    }

    private func unreadable(_ error: ProbeError) -> some View {
        ContentUnavailableView("No se puede leer", systemImage: "exclamationmark.triangle", description: Text(error.description))
    }

    @ViewBuilder private var detail: some View {
        if case .failure(let error) = list { unreadable(error) } else { chosen }
    }

    @ViewBuilder private var chosen: some View {
        switch series {
        case .success(let series): RunDetail(series: series)
        case .failure(let error): unreadable(error)
        case nil where list == nil: ProgressView()
        case nil where files.isEmpty:
            ContentUnavailableView("Aún no hay pruebas", systemImage: "chart.xyaxis.line")
        case nil where selection.count > 1:
            ContentUnavailableView("\(selection.count) pruebas elegidas", systemImage: "checklist")
        case nil where selection.isEmpty:
            ContentUnavailableView("Elige una prueba", systemImage: "chart.xyaxis.line")
        case nil: ProgressView()
        }
    }

    /// Fuera del hilo principal: para saber cuánto duró cada prueba hay que leer su archivo entero.
    private func reload() async {
        let dir = runner.resultsDir
        let found = await Task.detached { () -> Result<[ResultFile], ProbeError> in
            do { return .success(try ResultFile.list(in: dir)) } catch { return .failure(ProbeError(describe(error))) }
        }.value
        guard !Task.isCancelled else { return }
        list = found
        selection.formIntersection(files)
        if selection.isEmpty, let latest = files.max(by: { $0.date < $1.date }) { selection = [latest] }
    }

    private func clean(_ cleaning: Cleaning) {
        guard !runner.isRunning else { return }
        var problems: [String] = []
        func attempt(_ action: () throws -> Void) {
            do { try action() } catch { problems.append(describe(error)) }
        }
        attempt {
            // También frena una prueba lanzada desde la terminal.
            let lock = try lockDirectory(runner.resultsDir)
            defer { close(lock) }
            let names = switch cleaning {
            case .tests(let tests): tests.map(\.name)
            case .everything: try FileManager.default.contentsOfDirectory(atPath: runner.resultsDir.path)
            }
            for name in names {
                attempt {
                    try FileManager.default.trashItem(at: runner.resultsDir.appendingPathComponent(name), resultingItemURL: nil)
                }
            }
        }
        if !problems.isEmpty { cleaningProblem = problems.joined(separator: "\n") }
        cleanings += 1
    }
}

/// Lo que se va a mover a la Papelera.
private enum Cleaning {
    case tests(Set<ResultFile>)
    case everything

    var question: String {
        switch self {
        case .tests(let tests): tests.count == 1 ? "¿Mover esta prueba a la Papelera?" : "¿Mover \(tests.count) pruebas a la Papelera?"
        case .everything: "¿Mover todas las pruebas e informes a la Papelera?"
        }
    }

    var consequence: String {
        switch self {
        case .tests: "El próximo informe no contará con lo que quites. Puedes recuperarlo desde la Papelera."
        case .everything: "El próximo informe no tendrá con qué comparar. Los informes de fallo de macOS guardados no se tocan."
        }
    }
}

struct ResultFile: Identifiable, Hashable {
    let name: String
    let kind: TestKind
    let date: Date
    /// Lo que duró, en decenas desde los 20 s: dos pruebas iguales no duran exactamente lo mismo. nil si el archivo no
    /// se puede leer.
    let seconds: Int?
    var id: String { name }

    private struct Length: Decodable {
        struct Tick: Decodable { let t: Double }
        let ticks: [Tick]
    }

    /// Las pruebas de resultados/ (`<prefijo>-<fecha>.json`), de la más larga a la más corta y, a igual
    /// duración, de la más reciente a la más antigua.
    static func list(in dir: URL) throws -> [ResultFile] {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        // Sin la carpeta aún no hay pruebas: la crea la primera.
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: dir.path).compactMap { name -> ResultFile? in
            guard name.hasSuffix(".json"), let dash = name.firstIndex(of: "-"),
                  let kind = TestKind(rawValue: String(name[..<dash])),
                  let date = stamp.date(from: String(name[name.index(after: dash)...].dropLast(5))) else { return nil }
            // Si no se puede leer, al elegirla se ve por qué.
            let length = try? readResult(Length.self, dir.appendingPathComponent(name)).ticks.last?.t
            return ResultFile(name: name, kind: kind, date: date, seconds: length.map { Int($0 < 20 ? $0.rounded() : ($0 / 10).rounded() * 10) })
        }.sorted { ($0.seconds ?? -1, $0.date) > ($1.seconds ?? -1, $1.date) }
    }
}

/// Lo que se dibuja de una prueba. Minutos desde su inicio.
struct RunSeries: Sendable {
    struct Temperature: Sendable {
        let minute, celsius: Double
        let step: String
    }
    struct Power: Sendable {
        let minute, cpuW, gpuW: Double
    }
    struct Block: Sendable {
        let name: String
        let start, end: Double
    }
    var temperatures: [Temperature] = []
    var power: [Power] = []
    /// Los pasos con carga.
    var blocks: [Block] = []
    var steps: [StepSummary] = []
    var facts: [(name: String, value: String)] = []
    var errors = 0
    var abortReason: String?
    var problems: [String] = []

    init(_ kind: TestKind, _ url: URL) throws {
        switch kind {
        case .stress:
            let test = try readResult(StressTest.self, url)
            load(test)
            steps = test.comparableSummary
            for step in test.steps {
                guard let start = test.ticks.first(where: { $0.step == step.name })?.t, !step.power.isEmpty else { continue }
                let spacing = step.seconds / Double(step.power.count)
                power += step.power.enumerated().compactMap { index, sample in
                    guard let cpu = sample.cpuMw, let gpu = sample.gpuMw else { return nil }
                    return Power(minute: (start + (Double(index) + 0.5) * spacing) / 60, cpuW: cpu / 1000, gpuW: gpu / 1000)
                }
            }
            errors = test.summary.map(\.mismatches).reduce(0, +)
        case .memory:
            let test = try readResult(MemoryTest.self, url)
            load(test)
            errors = test.errorCount
            facts += [("Memoria probada", "\(num(Double(test.testedBytes) / 1e9, 1)) GB"),
                      ("Velocidad", "\(num(test.throughputGBps, 1)) GB/s")]
        case .ssd:
            let test = try readResult(SSDTest.self, url)
            load(test)
            errors = test.verificationErrors
            facts += [("Escritura", "\(num(test.sequentialWriteMBps)) MB/s"), ("Lectura", "\(num(test.sequentialReadMBps)) MB/s")]
        case .ane:
            let test = try readResult(ANETest.self, url)
            load(test)
            errors = test.mismatches
            facts.append(("Repeticiones por segundo", num(test.inferencesPerSecond)))
        case .stability:
            let test = try readResult(StabilityTest.self, url)
            load(test)
            errors = test.mismatches
            facts += [("Ciclos completos", "\(test.cycles)"), ("Fallos nuevos de macOS", "\(test.newReports.count)")]
            if !test.finished { abortReason = abortReason ?? "el proceso murió antes de acabar" }
        }
    }

    private mutating func load(_ test: some TestResult) {
        abortReason = test.abortReason
        problems = test.problems
        temperatures = test.ticks.compactMap { tick in
            tick.socDieMaxC.map { Temperature(minute: tick.t / 60, celsius: $0, step: tick.step) }
        }
        for tick in test.ticks where !["Reposo", "Enfriamiento", "Pausa", ""].contains(stepLabel(tick.step)) {
            if let last = blocks.last, last.name == tick.step {
                blocks[blocks.count - 1] = Block(name: last.name, start: last.start, end: tick.t / 60)
            } else {
                blocks.append(Block(name: tick.step, start: tick.t / 60, end: tick.t / 60))
            }
        }
        if let hottest = temperatures.map(\.celsius).max() { facts.append(("Temperatura máxima", "\(num(hottest, 1)) °C")) }
        if let last = test.ticks.last { facts.append(("Duración", clock(Int(last.t.rounded())))) }
    }
}

private struct RunDetail: View {
    let series: RunSeries
    @State private var pointer = ChartPointer()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) {
                    verdict
                    ForEach(series.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
                    HStack(alignment: .top, spacing: 28) {
                        ForEach(series.facts, id: \.name) { fact in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fact.name).font(.caption).foregroundStyle(.secondary)
                                Text(fact.value).font(.title3.weight(.semibold))
                            }
                        }
                    }
                }
                .cardStyle()
                temperatureChart.cardStyle()
                if !series.power.isEmpty { powerChart.cardStyle() }
                if !series.steps.isEmpty { stepTable.cardStyle() }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var verdict: some View {
        let good = series.errors == 0 && series.abortReason == nil && series.problems.isEmpty
        let text = if series.errors > 0 { series.errors == 1 ? "1 error" : "\(series.errors) errores" }
            else if let reason = series.abortReason { "No terminó: \(reason)" }
            else { good ? "Sin errores" : "Con avisos" }
        return Label(text, systemImage: good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.title2.bold())
            .foregroundStyle(good ? Color.statusGood : Color.primary)
    }

    private var temperatureChart: some View {
        let nearest = { (m: Double) in series.temperatures.min { abs($0.minute - m) < abs($1.minute - m) } }
        return VStack(alignment: .leading, spacing: 12) {
            PointerHeading(title: "Temperatura máxima del chip (°C)", hint: "En gris, los pasos con carga", pointer: pointer) {
                nearest($0).map { "\(stepLabel($0.step)) · \(clock(Int($0.minute * 60))) · \(num($0.celsius, 1)) °C" }
            }
            Chart {
                blockMarks
                ForEach(series.temperatures, id: \.minute) {
                    LineMark(x: .value("Minuto", $0.minute), y: .value("°C", $0.celsius))
                        .foregroundStyle(Color.temperatureSeries).lineStyle(StrokeStyle(lineWidth: 2))
                }
            }
            .chartYScale(domain: 20...100)
            .modifier(TimeAxis(end: end))
            .chartOverlay { PointerMark(pointer: pointer, chart: $0) { nearest($0).map { ($0.minute, $0.celsius) } } }
            .frame(height: 220)
        }
    }

    private var powerChart: some View {
        let nearest = { (m: Double) in series.power.min { abs($0.minute - m) < abs($1.minute - m) } }
        return VStack(alignment: .leading, spacing: 12) {
            PointerHeading(title: "Potencia (W)", hint: "Pasa el puntero por la gráfica para ver los valores", pointer: pointer) {
                nearest($0).map { "\(clock(Int($0.minute * 60))) · CPU \(num($0.cpuW, 1)) W · GPU \(num($0.gpuW, 1)) W" }
            }
            Chart {
                blockMarks
                ForEach(series.power, id: \.minute) {
                    LineMark(x: .value("Minuto", $0.minute), y: .value("W", $0.cpuW), series: .value("Bloque", "CPU"))
                        .foregroundStyle(by: .value("Bloque", "CPU"))
                    LineMark(x: .value("Minuto", $0.minute), y: .value("W", $0.gpuW), series: .value("Bloque", "GPU"))
                        .foregroundStyle(by: .value("Bloque", "GPU"))
                }
                .lineStyle(StrokeStyle(lineWidth: 2))
            }
            .chartForegroundStyleScale(["CPU": Color.cpuSeries, "GPU": Color.gpuSeries])
            .chartLegend(position: .top, alignment: .leading)
            .modifier(TimeAxis(end: end))
            .chartOverlay { PointerMark(pointer: pointer, chart: $0) { nearest($0).map { ($0.minute, nil) } } }
            .frame(height: 220)
        }
    }

    private var end: Double { max(series.temperatures.last?.minute ?? 0, series.power.last?.minute ?? 0, 0.1) }

    @ChartContentBuilder private var blockMarks: some ChartContent {
        ForEach(series.blocks, id: \.start) {
            RectangleMark(xStart: .value("Desde", $0.start), xEnd: .value("Hasta", $0.end))
                .foregroundStyle(Color.primary.opacity(0.06))
        }
    }

    private var stepTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChartHeading(title: "Pasos", detail: "Medias de la segunda mitad de cada paso")
            Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    Text("Paso").gridColumnAlignment(.leading)
                    ForEach(["Duración", "CPU (W)", "GPU (W)", "Máx. (°C)", "Errores"], id: \.self) { Text($0) }
                    Text("Presión térmica").gridColumnAlignment(.leading)
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(series.steps, id: \.name) { step in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text(stepLabel(step.name))
                        Text(clock(Int(step.seconds.rounded())))
                        Text(num(step.cpuW, 1))
                        Text(num(step.gpuW, 1))
                        Text(num(step.socDieMaxC, 1))
                        Text("\(step.mismatches)")
                        Text(step.thermalPressures.joined(separator: " → "))
                    }
                    .monospacedDigit()
                }
            }
        }
    }
}

private struct ChartHeading: View {
    let title, detail: String

    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Text(detail).font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// El minuto señalado, común a las dos gráficas. Solo lo leen `PointerHeading` y `PointerMark`: al mover el puntero, las
/// gráficas, que pueden tener miles de puntos, no se rehacen.
@MainActor @Observable
private final class ChartPointer {
    var minute: Double?
}

private struct PointerHeading: View {
    let title, hint: String
    let pointer: ChartPointer
    let detail: (Double) -> String?

    var body: some View { ChartHeading(title: title, detail: pointer.minute.flatMap(detail) ?? hint) }
}

/// Sigue al puntero y señala la lectura más cercana: una línea y, si tiene valor, su punto.
private struct PointerMark: View {
    let pointer: ChartPointer
    let chart: ChartProxy
    let nearest: (Double) -> (minute: Double, value: Double?)?

    var body: some View {
        GeometryReader { space in
            if let plot = chart.plotFrame.map({ space[$0] }) {
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    if case .active(let place) = phase, plot.contains(place) {
                        pointer.minute = chart.value(atX: place.x - plot.minX)
                    } else { pointer.minute = nil }
                }
                if let point = pointer.minute.flatMap(nearest), let x = chart.position(forX: point.minute) {
                    Group {
                        Rectangle().fill(.secondary).frame(width: 1, height: plot.height).position(x: plot.minX + x, y: plot.midY)
                        if let y = point.value.flatMap({ chart.position(forY: $0) }) {
                            Circle().fill(Color.temperatureSeries).frame(width: 9, height: 9)
                                .position(x: plot.minX + x, y: plot.minY + y)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

/// El eje del tiempo, igual en las dos gráficas.
private struct TimeAxis: ViewModifier {
    let end: Double

    /// Minutos entre marcas: el primer intervalo redondo con el que caben en ocho.
    private var spacing: Double {
        [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800].map { $0 / 60 }.first { end / $0 <= 8 } ?? 60
    }

    private func label(_ minute: Double) -> String {
        let seconds = Int((minute * 60).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    func body(content: Content) -> some View {
        content
            .chartXScale(domain: 0...end)
            .chartXAxis {
                AxisMarks(values: Array(stride(from: 0, through: max(0, end - spacing * 0.5), by: spacing))) { value in
                    AxisGridLine()
                    AxisValueLabel { Text(label(value.as(Double.self) ?? 0)) }
                }
            }
            .chartXAxisLabel("min:s", alignment: .trailing)
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine()
                    // Ancho fijo: así las dos gráficas empiezan en el mismo sitio.
                    AxisValueLabel { Text(num(value.as(Double.self))).frame(width: 26, alignment: .trailing) }
                }
            }
    }
}
