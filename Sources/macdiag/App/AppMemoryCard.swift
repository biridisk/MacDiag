import SwiftUI

/// Las apps que más memoria ocupan y las que no paran de crecer. Solo informa: cerrarlas es cosa del usuario.
struct AppMemoryCard: View {
    let detailed: Bool
    private struct Reading {
        let top: [AppMemory]
        let growth: [MemoryGrowth]
        /// Si la barra de menús está midiendo.
        let watched: Bool
    }
    @State private var reading: Result<Reading, Error>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                CardTitle(kind: .apps, card: nil, detailed: detailed)
                Spacer()
                Text("Con sus procesos auxiliares").font(.caption).foregroundStyle(.secondary)
            }
            switch reading {
            case .success(let reading): content(reading)
            case .failure(let error): Text("Sin leer · \(describe(error))").font(.caption).foregroundStyle(.secondary)
            case nil: ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: detailed ? 73 : 61)
            }
        }
        .font(detailed ? .body : .caption)
        .cardStyle(padding: LiveCards.gap(detailed))
        .task {
            while !Task.isCancelled {
                reading = await Task.detached(priority: .utility) { Result { try Self.read() } }.value
                repeat {
                    try? await Task.sleep(for: .seconds(10), tolerance: .seconds(1))
                } while !Task.isCancelled && !NSApp.occlusionState.contains(.visible)
            }
        }
    }

    private nonisolated static func read() throws -> Reading {
        let apps = try readAppMemory(), log = try AppMemoryLog(baseDir: defaultDataDir)
        return Reading(top: Array(apps.prefix(8)), growth: log.isCurrent ? log.growth(of: apps) : [], watched: log.isCurrent)
    }

    @ViewBuilder private func content(_ reading: Reading) -> some View {
        ForEach(reading.growth, id: \.name) { app in
            HStack(spacing: 6) {
                VerdictIcon(verdict: .attention)
                Text("\(app.name) ha crecido de \(gigabytes(Double(app.from))) a \(gigabytes(Double(app.to))) en \(elapsed(since: app.since))")
            }
            .lineLimit(1)
            .help("Cuenta también lo que ha lanzado. Si no lo explica lo que tienes abierto, guarda tu trabajo y reiníciala.")
        }
        HStack(alignment: .top, spacing: 3 * LiveCards.gap(detailed)) {
            ForEach([reading.top.prefix(4), reading.top.dropFirst(4)], id: \.startIndex) { column in
                VStack(spacing: 3) {
                    ForEach(column, id: \.name) { app in
                        IndicatorRow(indicator: Indicator(name: app.name, value: gigabytes(Double(app.bytes)),
                                                          note: app.processes == 1 ? "1 proceso" : "\(app.processes) procesos"),
                                     showsNote: false)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        if !reading.watched {
            Text("Sin aviso de crecimiento: la barra de menús no está midiendo").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func elapsed(since date: Date) -> String {
        let minutes = Int(Date.now.timeIntervalSince(date) / 60)
        return minutes < 120 ? "\(minutes) min" : "\(minutes / 60) h"
    }
}
