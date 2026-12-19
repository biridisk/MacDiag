import SwiftUI

struct TestsView: View {
    let runner: TestRunner
    let showResult: () -> Void
    @State private var asking: TestKind?
    /// Por qué no se puede empezar ahora mismo; nil si se puede.
    @State private var blocker: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    conditions
                    ForEach(TestKind.allCases) { row($0).cardStyle() }
                }
                .padding(16)
            }
            if runner.job != nil {
                Divider()
                RunPanel(runner: runner, showResult: showResult)
            }
        }
        .task {
            while !Task.isCancelled {
                blocker = currentBlocker()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(item: $asking) { kind in
            StartSheet(kind: kind, duration: runner.durations[kind, default: 0]) { runner.start(job(kind)) }
        }
    }

    @ViewBuilder private var conditions: some View {
        if runner.isRunning {
            Label("Hay una prueba en marcha", systemImage: "hourglass").font(.callout)
        } else {
            readiness
        }
    }

    private var readiness: some View {
        Label {
            Text(blocker ?? "Se puede empezar: cargador enchufado, batería al 50 % o más y Mac sin calentar")
        } icon: {
            Image(systemName: blocker == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(blocker == nil ? Color.statusGood : Color.primary)
        }
        .font(.callout)
    }

    private func row(_ kind: TestKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: kind.symbol).font(.title2).frame(width: 30).foregroundStyle(Color.cpuSeries)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.headline)
                Text(kind.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if !kind.choices.isEmpty {
                Pills(options: kind.choices, selection: duration(kind)) { value in
                    Text(clock(kind.totalSeconds(value))).help(kind.durationHelp(value))
                }
                .disabled(runner.isRunning)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Duración de \(kind.title)")
            } else {
                Text(clock(kind.totalSeconds(0))).foregroundStyle(.secondary).padding(.trailing, 8)
            }
            Button("Empezar") { asking = kind }
                .buttonStyle(PillButtonStyle())
                .disabled(runner.isRunning || blocker != nil)
                .accessibilityLabel("Empezar la prueba de \(kind.title)")
        }
    }

    private func duration(_ kind: TestKind) -> Binding<Int> {
        Binding { runner.durations[kind, default: 0] } set: { runner.durations[kind] = $0 }
    }

    private func job(_ kind: TestKind) -> TestRunner.Job { .test(kind, duration: runner.durations[kind, default: 0]) }

    private func currentBlocker() -> String? {
        do {
            guard let problem = safetyProblem(try readPower(), thermalAllowed: ["nominal"]) else { return nil }
            switch problem.cause {
            case .thermal: return "El Mac está caliente: espera unos minutos a que se enfríe"
            default: return "Ahora no se puede empezar: \(problem.text)"
            }
        } catch { return "No se puede leer el estado del Mac: \(describe(error))" }
    }
}

/// Qué va a pasar exactamente, antes de empezar.
private struct StartSheet: View {
    let kind: TestKind
    let duration: Int
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(kind.title, systemImage: kind.symbol)
                Spacer()
                Text(clock(kind.totalSeconds(duration))).foregroundStyle(.secondary)
            }
            .font(.title3.weight(.semibold))
            let steps = kind.steps(duration)
            if !steps.isEmpty {
                TitledCard(title: kind.stepsTitle) {
                    Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                        ForEach(steps, id: \.name) { step in
                            GridRow {
                                Text(step.name)
                                Text(step.time).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            TitledCard(title: "Qué hace") {
                ForEach(kind.facts, id: \.self) { Label($0, systemImage: "checkmark") }
            }
            TitledCard(title: "Se para sola si") {
                ForEach(kind.stops, id: \.self) { Label($0, systemImage: "stop.circle") }
            }
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }
                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 8)
                    .keyboardShortcut(.cancelAction)
                Button("Empezar") {
                    dismiss()
                    start()
                }
                .buttonStyle(PillButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Lo que está corriendo o lo último que corrió, con su salida tal cual.
struct RunPanel: View {
    let runner: TestRunner
    var showResult: (() -> Void)?
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(runner.job?.title ?? "").font(.headline)
                if runner.stopping && runner.isRunning {
                    Text("Parando y guardando lo hecho…").foregroundStyle(.secondary)
                } else if runner.isRunning {
                    TimelineView(.periodic(from: runner.startedAt, by: 1)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(runner.startedAt)))
                        let total = runner.job?.estimatedSeconds ?? 1
                        HStack {
                            ProgressView(value: Double(min(elapsed, total)), total: Double(total)).frame(width: 160)
                            Text(elapsed <= total ? "\(clock(elapsed)) de unos \(clock(total))" : "\(clock(elapsed)): acabando")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                } else if let outcome = runner.outcome {
                    Label(outcome.text, systemImage: outcome.good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(outcome.good ? Color.statusGood : Color.primary)
                }
                Spacer()
                if let showResult, runner.outcome?.good == true { Button("Ver resultado", action: showResult) }
                if runner.isRunning {
                    Button(runner.stopping ? "Salir sin guardar" : "Parar", role: .destructive) { runner.stop() }
                }
            }
            if runner.isRunning, case .test(let kind, let duration) = runner.job { stepList(kind, duration) }
            ForEach(runner.outcome?.reasons ?? [], id: \.self) { Text($0).textSelection(.enabled) }
            Toggle("Detalles técnicos", isOn: $showDetails).toggleStyle(.button).controlSize(.small)
            if showDetails { output }
        }
        .padding()
    }

    /// Los pasos: los hechos, el actual y los que faltan. En la estabilidad, los del ciclo en curso.
    @ViewBuilder private func stepList(_ kind: TestKind, _ duration: Int) -> some View {
        let steps = kind.steps(duration)
        let current = steps.firstIndex { runner.currentStep?.hasPrefix($0.name) == true } ?? -1
        if !steps.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    GridRow {
                        Image(systemName: index < current ? "checkmark.circle.fill" : index == current ? "play.circle.fill" : "circle")
                            .foregroundStyle(index == current ? Color.accentColor : Color.secondary)
                        Text(step.name).fontWeight(index == current ? .bold : .regular)
                        Text(step.time).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var output: some View {
        GeometryReader { area in
            ScrollView([.vertical, .horizontal]) {
                Text(runner.lines.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize()
                    .frame(minWidth: area.size.width, minHeight: area.size.height, alignment: .topLeading)
            }
            .defaultScrollAnchor(.bottomLeading)
        }
        .frame(height: 180)
    }
}
