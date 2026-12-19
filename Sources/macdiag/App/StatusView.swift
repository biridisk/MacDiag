import SwiftUI

/// Todo el Mac en una página: lo que pasa ahora y, aparte, los resultados del último informe.
struct StatusView: View {
    let runner: TestRunner
    let live: LiveReadings
    @State private var loaded: Loaded?
    @State private var problem: String?
    @State private var readReports = false

    private static let what = "Lee la temperatura, la batería, la memoria, el SMART del SSD y el registro de las últimas "
        + "24 h, copia los informes de fallo nuevos de macOS y valora todas las pruebas guardadas. No carga el Mac. Tarda "
        + "unos 35 s."

    private struct Loaded {
        let report: Report
        let url: URL
    }

    var body: some View {
        VStack(spacing: 0) {
            content(loaded?.report)
            if case .report = runner.job, runner.isRunning || runner.outcome?.good == false {
                Divider()
                RunPanel(runner: runner)
            }
        }
        .task { await live.run(Component.allCases) }
        .onAppear(perform: load)
        .onChange(of: runner.isRunning) { load() }
    }

    private func load() {
        loaded = nil
        problem = nil
        do {
            guard FileManager.default.fileExists(atPath: runner.resultsDir.path) else { return }
            let names = try FileManager.default.contentsOfDirectory(atPath: runner.resultsDir.path)
            guard let last = names.filter({ $0.hasPrefix("informe-") && $0.hasSuffix(".json") }).max() else { return }
            let url = runner.resultsDir.appendingPathComponent(last)
            loaded = Loaded(report: try readResult(Report.self, url), url: url)
        } catch { problem = "No se puede leer el último informe: \(describe(error))" }
    }

    /// Rehace el informe leyendo por dentro los informes de fallo.
    private func readPanic() {
        readReports = true
        runner.start(.report(readReports: true))
    }

    /// Lo apunta y rehace el informe, para que el veredicto cambie.
    private func markPanicsSeen() {
        guard !runner.isRunning, let loaded else { return }
        do {
            try SeenPanics(baseDir: defaultDataDir).mark(until: loaded.report.generatedAt)
            runner.start(.report(readReports: readReports))
        } catch {
            self.loaded = nil
            problem = "No se puede apuntar que lo has visto: \(describe(error))"
        }
    }

    private func content(_ report: Report?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LiveCards.gap(true)) {
                LiveCards(live: live, detailed: true)
                HStack(alignment: .top) {
                    SystemStrip(live: live)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Barra al iniciar sesión").font(.caption).foregroundStyle(.secondary)
                        MenuBarToggle().labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(.cpuSeries)
                    }
                    .fixedSize()
                    .help("Muestra MacDiag en la barra de menús, ya y en cada inicio de sesión")
                }
                .cardStyle()
                Failures(live: live)
                reportHeader
                if let report { results(report) } else {
                    Text(problem ?? "Aún no hay informe. \(Self.what)").foregroundStyle(.secondary)
                }
            }
            .padding(LiveCards.gap(true))
        }
    }

    private var reportHeader: some View {
        HStack(spacing: 10) {
            Text("Último informe").font(.title3.weight(.semibold))
            if let loaded {
                Button { NSWorkspace.shared.open(loaded.url.deletingPathExtension().appendingPathExtension("md")) } label: {
                    Label(loaded.report.generatedAt.formatted(date: .long, time: .shortened), systemImage: "arrow.up.forward.square")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Abre el documento. Describe lo que se ha podido medir; no es una garantía.")
            }
            Spacer()
            Toggle("Leer los informes de fallo", isOn: $readReports)
                .toggleStyle(.checkbox)
                .help("Lee por dentro las copias guardadas de los panics y de los apagados atascados. Sin marcar, solo se listan.")
            Button("Hacer un informe") { runner.start(.report(readReports: readReports)) }
                .buttonStyle(PillButtonStyle())
                .help(Self.what)
                .disabled(runner.isRunning)
        }
        .padding(.top, 8)
    }

    @ViewBuilder private func results(_ report: Report) -> some View {
        ForEach(Component.allCases, id: \.self) { component in
            let findings = report.findings(of: component)
            if !findings.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Text(component.rawValue).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(findings.filter { $0.verdict >= .attention }, id: \.id, content: row)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: 2), spacing: 6) {
                            ForEach(findings.filter { $0.verdict < .attention }, id: \.id, content: row)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .cardStyle()
            }
        }
        let unchecked = report.unavailable.map { "• \($0)" } + report.unreadFiles.map { "• Archivo no leído: \($0)" }
        if !unchecked.isEmpty {
            DetailsButton(heading: "Sin comprobar") {
                VStack(alignment: .leading, spacing: 6) { ForEach(unchecked, id: \.self) { Text($0) } }.cardStyle(padding: 12)
            } label: { Text("Sin comprobar: \(unchecked.count) ›").foregroundStyle(.secondary) }
        }
    }

    /// Lo que está bien, en una línea que se pulsa; lo demás, entero.
    @ViewBuilder private func row(_ finding: Finding) -> some View {
        let isPanic = finding.area == "Panics" && finding.verdict == .attention
        let detail = FindingDetail(finding: finding, readPanic: isPanic && !readReports ? readPanic : nil,
                                   markSeen: isPanic ? markPanicsSeen : nil)
        if finding.verdict >= .attention { detail } else {
            DetailsButton(heading: finding.area) { detail.cardStyle(padding: 12) } label: {
                HStack {
                    VerdictIcon(verdict: finding.verdict)
                    Text(finding.title).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .help(finding.title)
        }
    }
}

/// Vista propia para que cada lectura no rehaga la página entera, con su informe.
private struct SystemStrip: View {
    let live: LiveReadings

    var body: some View { Strip(indicators: live.card(.system)?.slow ?? []) }
}

private extension Finding {
    /// Dos panics distintos pueden llevar el mismo título.
    var id: String { ([area, title] + sources + evidence).joined(separator: "|") }
}

private struct FindingDetail: View {
    let finding: Finding
    let readPanic: (() -> Void)?
    let markSeen: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VerdictIcon(verdict: finding.verdict)
                Text(finding.title)
            }
            Group {
                ForEach(finding.evidence, id: \.self) { Text("• \($0)") }
                if let recommendation = finding.recommendation { Text("Qué hacer: \(recommendation)").bold() }
                if let context = finding.context { Text(context).foregroundStyle(.secondary) }
                Text("Confianza \(finding.confidence.rawValue)")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if let readPanic { Button("Leer el panic", action: readPanic) }
                    if let markSeen { Button("Ya lo he visto", action: markSeen) }
                }
            }
            .padding(.leading, 24)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct VerdictIcon: View {
    let verdict: Verdict?

    var body: some View {
        switch verdict {
        case .noProblem: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.statusGood)
        case .usagePattern: Image(systemName: "person.crop.circle.badge.clock").foregroundStyle(.secondary)
        case .attention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.statusWarning)
        case .possibleFault: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.statusCritical)
        case nil: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}
