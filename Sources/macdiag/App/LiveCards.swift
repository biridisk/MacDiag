import SwiftUI

// Las tarjetas en vivo, comunes a la página «Estado» y al panel de la barra de menús. El chip se dibuja por bloques
// que se llenan según trabajan; lo demás, con una barra de nivel.

/// Las lecturas en vivo. Los lectores y lo último leído se conservan: una vista que se abre ya tiene qué enseñar.
@MainActor @Observable
final class LiveReadings {
    private var readings: [Component: LiveReading] = [:]
    /// Los últimos 60 porcentajes del chip: un minuto.
    private(set) var trends: [LiveCard.Kind: [Double]] = [:]

    @ObservationIgnored private let detailed: Bool
    @ObservationIgnored private var readers: [Component: @Sendable () -> LiveReading] = [:]
    @ObservationIgnored private var readAt: [Component: ContinuousClock.Instant] = [:]
    /// Un lector no admite dos lecturas a la vez, y al volver a «Estado» la anterior puede seguir en marcha.
    @ObservationIgnored private var busy: Set<Component> = []
    private let queue = DispatchQueue(label: "lecturas", qos: .utility, attributes: .concurrent)

    /// Si hay alguien mirando: si no, no se lee.
    @ObservationIgnored private let isVisible: @MainActor () -> Bool

    init(detailed: Bool, isVisible: @escaping @MainActor () -> Bool) {
        self.detailed = detailed
        self.isVisible = isVisible
    }

    func card(_ kind: LiveCard.Kind) -> LiveCard? {
        var card = readings.values.lazy.flatMap(\.cards).first { $0.kind == kind }
        card?.live += readings.values.flatMap { $0.additions[kind] ?? [] }
        return card
    }

    /// Fuentes que no se han podido leer y por qué.
    var failures: [String] { Component.allCases.flatMap { readings[$0]?.failures ?? [] } }

    /// Lee cada segundo lo que toque, hasta que se cancele; sin nada a la vista, espera.
    func run(_ components: [Component], onUpdate: () -> Void = {}) async {
        while !Task.isCancelled {
            await refresh(components)
            onUpdate()
            repeat {
                try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100))
            } while !Task.isCancelled && !isVisible()
        }
    }

    /// Todo lo leído se publica de una vez: un solo redibujado por segundo.
    private func refresh(_ components: [Component]) async {
        let now = ContinuousClock.now
        let due = components.filter { component in
            // Medio segundo de margen: el ciclo no es exacto.
            !busy.contains(component)
                && readAt[component].map { now - $0 > .seconds(component.secondsBetweenReadings - 0.5) } ?? true
        }
        guard !due.isEmpty else { return }
        busy.formUnion(due)
        let known = readers, detailed = detailed
        let results = await withCheckedContinuation { done in
            queue.async {
                done.resume(returning: due.map { component in
                    let read = known[component] ?? component.makeReader(detailed: detailed)
                    return (component: component, read: read, reading: read())
                })
            }
        }
        busy.subtract(due)
        var latest = readings
        for (component, read, reading) in results {
            // Solo la primera vez: Swift envuelve la función al sacarla de la tupla, y guardarla en cada lectura sumaba una
            // capa por segundo hasta agotar la pila.
            if readers[component] == nil { readers[component] = read }
            latest[component] = reading
            if component == .soc { addTrends(reading, at: now) }
            readAt[component] = now
        }
        readings = latest
    }

    private func addTrends(_ reading: LiveReading, at now: ContinuousClock.Instant) {
        // Tras una pausa, la gráfica uniría momentos separados.
        var next = readAt[.soc].map { now - $0 < .seconds(5) } ?? false ? trends : [:]
        for card in reading.cards {
            if let gauge = card.gauge { next[card.kind] = (next[card.kind] ?? []).suffix(59) + [gauge.percent] }
        }
        trends = next
    }
}

private extension LiveCard.Kind {
    var symbol: String {
        switch self {
        case .cpu: "cpu"
        case .gpu: "square.grid.3x3.fill"
        case .memory: "memorychip"
        case .battery: "battery.100percent"
        case .ssd: "internaldrive"
        case .system: "laptopcomputer"
        case .power: "bolt"
        case .ane: "brain"
        case .network: "network"
        case .apps: "square.stack.3d.up"
        }
    }
    var color: Color {
        switch self {
        case .gpu: .gpuSeries
        case .battery: .statusGood
        case .ssd, .ane: .temperatureSeries
        default: .cpuSeries
        }
    }
}

private extension LiveCard {
    /// Los de las gráficas, que se distinguen también con daltonismo.
    static let partColors: [Color] = [.cpuSeries, .gpuSeries, .temperatureSeries]

    /// El color de la fila que explica una parte del nivel; nil en las demás.
    func partColor(_ name: String) -> Color? { parts.firstIndex { $0.name == name }.map { Self.partColors[$0] } }
}

/// El Mac en vivo, igual en «Estado» y en el panel: el chip, con su memoria; lo que gasta todo; la batería y el SSD.
struct LiveCards: View {
    let live: LiveReadings
    let detailed: Bool

    /// El único aire: bordes, separación entre tarjetas y entre columnas salen de él.
    static func gap(_ detailed: Bool) -> CGFloat { detailed ? 14 : 10 }

    var body: some View {
        let gap = Self.gap(detailed)
        VStack(spacing: gap) {
            VStack(spacing: gap) {
                ChipPieces(live: live, detailed: detailed)
                Divider()
                Level(kind: .memory, live: live, detailed: detailed, columns: 2)
            }
            .cardStyle(padding: gap)
            AppMemoryCard(detailed: detailed)
            Level(kind: .power, live: live, detailed: detailed, columns: 2).cardStyle(padding: gap)
            HStack(alignment: .top, spacing: gap) {
                ForEach([LiveCard.Kind.battery, .ssd], id: \.self) {
                    Level(kind: $0, live: live, detailed: detailed, columns: 1).cardStyle(padding: gap, fillsHeight: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            NetworkLine(card: live.card(.network), detailed: detailed).cardStyle(padding: gap)
        }
    }
}

/// La red no tiene nivel: todo en una línea.
private struct NetworkLine: View {
    let card: LiveCard?
    let detailed: Bool

    var body: some View {
        HStack(spacing: 3 * LiveCards.gap(detailed)) {
            CardTitle(kind: .network, card: card, detailed: detailed).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(card?.live ?? [], id: \.name) { IndicatorRow(indicator: $0, showsNote: false).frame(width: detailed ? 170 : 115) }
        }
        .font(detailed ? .body : .caption)
    }
}

/// Las tres piezas del chip que trabajan, una al lado de la otra. La CPU, con más núcleos y datos, ocupa lo que dejan las otras.
private struct ChipPieces: View {
    let live: LiveReadings
    let detailed: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 2 * LiveCards.gap(detailed)) {
            piece(.cpu).frame(maxWidth: .infinity)
            ForEach([LiveCard.Kind.gpu, .ane], id: \.self) { piece($0).frame(width: detailed ? 180 : 122) }
        }
    }

    private func piece(_ kind: LiveCard.Kind) -> some View {
        let card = live.card(kind)
        return VStack(alignment: .leading, spacing: 8) {
            CardHeader(kind: kind, card: card, detailed: detailed)
            ZStack {
                Sparkline(values: live.trends[kind] ?? [], closed: true)
                    .fill(LinearGradient(colors: [kind.color.opacity(0.35), kind.color.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                Sparkline(values: live.trends[kind] ?? [])
                    .stroke(kind.color, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            }
            .frame(height: detailed ? 30 : 20)
            .overlay(alignment: .bottom) { kind.color.opacity(0.25).frame(height: 1) }
            .help("Último minuto")
            ChipBlocks(groups: card?.blocks ?? [], color: kind.color)
                .frame(height: detailed ? 78 : 56)
            Rows(card: card, detailed: detailed, columns: 1)
        }
    }
}

/// Cada bloque del chip se llena desde abajo, con su nombre dentro y su porcentaje debajo. Si es uno solo, su porcentaje
/// ya está en la cabecera: debajo va su nombre.
private struct ChipBlocks: View {
    let groups: [[Gauge]]
    let color: Color

    var body: some View {
        GeometryReader { space in
            let gap = 3.0
            // Los núcleos E, el segundo grupo de la CPU, son más pequeños.
            let small = groups.indices.map { $0 > 0 }
            let count = groups.joined().count
            let units = zip(groups, small).map { Double($0.count) * ($1 ? 1 : 1.3) }.reduce(0, +)
            let unit = max(0, space.size.width - gap * Double(count - 1)) / max(units, 1)
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(groups.indices, id: \.self) { group in
                    ForEach(groups[group], id: \.name) {
                        block($0, width: unit * (small[group] ? 1 : 1.3), height: (space.size.height - 13) * (small[group] ? 0.75 : 1))
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var single: Bool { groups.joined().count == 1 }

    private func block(_ block: Gauge, width: Double, height: Double) -> some View {
        VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                color.opacity(0.16)
                color.frame(height: height * min(max(block.percent / 100, 0), 1))
            }
            .overlay(alignment: .top) {
                if !single { label(block.name).foregroundStyle(.primary.opacity(0.75)).padding(.top, 3) }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            label(single ? block.name : num(block.percent)).foregroundStyle(.secondary).frame(width: width, height: 11)
        }
        .help(single ? "" : "\(block.name): \(num(block.percent)) %")
    }

    /// Un «100» no cabe en un núcleo E a tamaño normal: se reduce lo justo.
    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 8, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
    }
}

private struct Sparkline: Shape {
    let values: [Double]
    /// Cerrada hasta la base, para rellenarla.
    var closed = false

    /// La última lectura, a la derecha.
    func path(in rect: CGRect) -> Path {
        let step = rect.width / 59
        var points = values.enumerated().map { index, value in
            CGPoint(x: rect.maxX - Double(values.count - 1 - index) * step,
                    y: rect.maxY - rect.height * min(max(value / 100, 0), 1))
        }
        if closed, let first = points.first {
            points += [CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: first.x, y: rect.maxY)]
        }
        return Path { $0.addLines(points) }
    }
}

/// Un nivel, con sus partes si se conocen, y sus datos debajo.
private struct Level: View {
    let kind: LiveCard.Kind
    let live: LiveReadings
    let detailed: Bool
    let columns: Int

    var body: some View {
        let card = live.card(kind)
        VStack(alignment: .leading, spacing: 8) {
            CardHeader(kind: kind, card: card, detailed: detailed)
            GeometryReader { space in
                ZStack(alignment: .leading) {
                    color.opacity(0.16)
                    if let parts = card?.parts, !parts.isEmpty {
                        HStack(spacing: 1) {
                            ForEach(parts.indices, id: \.self) { index in
                                LiveCard.partColors[index]
                                    .frame(width: space.size.width * parts[index].percent / 100)
                                    .help("\(parts[index].name): \(num(parts[index].percent)) %")
                            }
                        }
                    } else {
                        color.frame(width: space.size.width * min(max((card?.gauge?.percent ?? 0) / 100, 0), 1))
                    }
                }
                .frame(width: space.size.width, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            .frame(height: 8)
            .help(card?.gauge?.name ?? "")
            Rows(card: card, detailed: detailed, columns: columns)
        }
    }

    private var color: Color {
        kind == .battery && (live.card(kind)?.gauge?.percent ?? 100) <= 20 ? .statusCritical : kind.color
    }
}

/// Varios datos en una sola línea, cada uno bajo su nombre.
struct Strip: View {
    let indicators: [Indicator]

    var body: some View {
        HStack(alignment: .top) {
            ForEach(indicators, id: \.name) { indicator in
                VStack(alignment: .leading) {
                    Text(indicator.name).font(.caption).foregroundStyle(.secondary)
                    Text(indicator.value ?? "Sin dato").font(.body).monospacedDigit()
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(indicator.note ?? "")
            }
        }
    }
}

struct Failures: View {
    let live: LiveReadings

    var body: some View {
        ForEach(live.failures, id: \.self) {
            Text("Sin leer · \($0)").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// La misma cabecera en todas las tarjetas: icono, nombre y porcentaje.
struct CardTitle: View {
    let kind: LiveCard.Kind
    let card: LiveCard?
    let detailed: Bool

    var body: some View {
        let size: CGFloat = detailed ? 16 : 13
        HStack(spacing: 6) {
            // Los símbolos tienen proporciones distintas: todos caben en el mismo cuadro.
            Group {
                if kind == .battery { BatteryIcon(percent: card?.gauge?.percent ?? 0) } else {
                    // Las patillas de la CPU son finas y su cuerpo parece menor que la GPU: se compensa.
                    Image(systemName: kind.symbol).resizable().scaledToFit().scaleEffect(kind == .cpu ? 1.14 : 1)
                }
            }
            .frame(width: size + 4, height: size)
            .foregroundStyle(kind.color)
            Text(kind.rawValue).font(.system(size: size, weight: .semibold))
        }
        .lineLimit(1)
    }
}

private struct CardHeader: View {
    let kind: LiveCard.Kind
    let card: LiveCard?
    let detailed: Bool

    private var inWatts: Bool { kind == .power || kind == .ane }

    var body: some View {
        HStack(spacing: 6) {
            CardTitle(kind: kind, card: card, detailed: detailed)
            if detailed, let groups = card?.groups, !groups.isEmpty {
                DetailsButton(heading: kind.rawValue) {
                    ForEach(groups, id: \.title) { group in
                        TitledCard(title: group.title) {
                            ForEach(group.indicators, id: \.name) { IndicatorRow(indicator: $0, showsNote: true) }
                        }
                    }
                } label: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                .help("Todos los datos de \(kind.rawValue)")
                .accessibilityLabel("Todos los datos de \(kind.rawValue)")
            }
            Spacer(minLength: 4)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(inWatts ? num(card?.watts, 1) : num(card?.gauge?.percent))
                    .font(.system(size: detailed ? 26 : 18, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(inWatts ? "W" : "%").font(.system(size: detailed ? 13 : 11)).foregroundStyle(.secondary)
            }
            .help(card?.gauge?.name ?? "")
        }
        .lineLimit(1)
    }
}

/// Como la de la barra de menús: el símbolo de macOS es tan ancho que aquí quedaría muy bajo.
private struct BatteryIcon: View {
    let percent: Double

    var body: some View {
        GeometryReader { space in
            let body = CGSize(width: space.size.width - 2.5, height: space.size.height * 0.85)
            HStack(spacing: 1) {
                RoundedRectangle(cornerRadius: body.height * 0.28).strokeBorder(lineWidth: 1.2)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: body.height * 0.14)
                            .frame(width: max(0, body.width - 4.8) * min(max(percent / 100, 0), 1))
                            .padding(2.4)
                    }
                    .frame(width: body.width, height: body.height)
                Capsule().frame(width: 1.5, height: body.height * 0.4)
            }
            .frame(height: space.size.height)
        }
    }
}

private struct Rows: View {
    let card: LiveCard?
    let detailed: Bool
    let columns: Int

    var body: some View {
        let problems = card?.groups.flatMap(\.indicators).filter { $0.problem != nil } ?? []
        // Un dato con aviso sustituye al del mismo nombre.
        let slow = (card?.slow ?? []).filter { row in !problems.contains { $0.name == row.name } }
        let rows = (card?.live ?? []) + (detailed ? slow + problems : [])
        let perColumn = max(1, (rows.count + columns - 1) / columns)
        // Se llena por columnas: lo que va seguido, como las partes de la memoria, queda junto.
        // Entre columnas, lo mismo que entre los datos de dos tarjetas vecinas: todo queda alineado.
        HStack(alignment: .top, spacing: 3 * LiveCards.gap(detailed)) {
            ForEach(Array(stride(from: 0, to: rows.count, by: perColumn)), id: \.self) { start in
                VStack(spacing: 3) {
                    ForEach(rows[start..<min(start + perColumn, rows.count)], id: \.name) {
                        IndicatorRow(indicator: $0, showsNote: false, swatch: card?.partColor($0.name))
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .font(detailed ? .body : .caption)
    }
}

/// La tarjeta de toda la app: páginas, panel y ventanas emergentes.
extension View {
    func cardStyle(padding: CGFloat = 14, fillsHeight: Bool = false) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Un bloque con título dentro de una ventana emergente.
struct TitledCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(Color.cpuSeries)
            content()
        }
        .cardStyle(padding: 12)
    }
}

/// Lo que se pulsa para ver lo secundario en una ventana emergente.
struct DetailsButton<Content: View, Label: View>: View {
    let heading: String
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> Label
    @State private var open = false

    var body: some View {
        Button { open = true } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(heading).font(.title3.weight(.semibold))
                    // Lo corto, a su medida; lo largo, con desplazamiento.
                    ViewThatFits(in: .vertical) {
                        blocks
                        ScrollView { blocks }
                    }
                }
                .padding(14)
                .frame(width: 420)
                .frame(maxHeight: 560)
            }
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct IndicatorRow: View {
    let indicator: Indicator
    let showsNote: Bool
    var swatch: Color?

    var body: some View {
        HStack(spacing: 6) {
            if let swatch { RoundedRectangle(cornerRadius: 2).fill(swatch).frame(width: 8, height: 8) }
            VStack(alignment: .leading) {
                Text(indicator.name).foregroundStyle(showsNote ? .primary : .secondary)
                if showsNote, let note = indicator.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                if let problem = indicator.problem { Text(problem).font(.caption.bold()) }
            }
            Spacer(minLength: 4)
            Text(indicator.value ?? "Sin dato").monospacedDigit()
                .foregroundStyle(indicator.value == nil ? .secondary : .primary)
            if indicator.problem != nil { VerdictIcon(verdict: .possibleFault) }
        }
        .lineLimit(showsNote ? nil : 1)
        .help(indicator.note ?? "")
    }
}
