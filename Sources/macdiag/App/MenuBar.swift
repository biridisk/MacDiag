import AppKit
import ServiceManagement
import SwiftUI

// MacDiagBarra.app: los datos en vivo en la barra de menús, en un proceso propio que no carga la ventana. La barra y el panel
// comparten las lecturas, una vez por segundo: el panel se abre con los datos puestos.

let menuBarIdentifier = "eus.macdiag.barra"

@MainActor
func runMenuBar() -> Never {
    // Manda la última que se abre: así no quedan dos iconos tras instalar o activar el inicio automático.
    let started = NSRunningApplication.current.launchDate ?? .now
    NSRunningApplication.runningApplications(withBundleIdentifier: menuBarIdentifier)
        .filter { $0 != .current && ($0.launchDate ?? .distantPast) < started }.forEach { $0.terminate() }
    let app = NSApplication.shared  // antes que el delegado, que ya pide sitio en la barra
    let delegate = MenuBarDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
    exit(0)
}

/// Lo que se ve en la barra, ya en texto: si no cambia, no se redibuja.
private struct BarContent: Equatable {
    var memory = BarValues(), cpu = BarValues(), gpu = BarValues()
    /// nil si no hay batería o no se puede leer.
    var battery: BarValues?
    var batteryPercent = 0.0
    /// Fuentes que no se han podido leer y por qué.
    var failures: [String] = []
}

@MainActor
private extension BarContent {
    init(_ live: LiveReadings) {
        self.init(memory: live.card(.memory)?.bar ?? BarValues(), cpu: live.card(.cpu)?.bar ?? BarValues(),
                  gpu: live.card(.gpu)?.bar ?? BarValues(), failures: live.failures)
        if let card = live.card(.battery), let gauge = card.gauge { (battery, batteryPercent) = (card.bar, gauge.percent) }
    }
}

@MainActor
private final class MenuBarDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: BarView.width)
    private let bar = BarView()
    private let popover = NSPopover()
    /// El clic en el icono cierra el panel antes de llegar al botón: sin esto, lo volvería a abrir.
    private var closedAt = Date.distantPast
    /// Avisa de los clics en otras apps mientras el panel está abierto.
    private var outsideClicks: Any?
    // Solo se para con la pantalla apagada: `occlusionState` llega a dar por oculta la barra con el panel abierto.
    private let live = LiveReadings(detailed: false) { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { fatalError("macOS no da sitio en la barra de menús") }
        for view in [BarIcons(), bar] {
            view.frame = button.bounds
            view.autoresizingMask = [.width, .height]
            button.addSubview(view)
        }
        button.target = self
        button.action = #selector(togglePanel)
        button.setAccessibilityLabel("MacDiag")
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self

        Task {
            await live.run([.soc, .memory, .battery, .ssd, .network]) { show(BarContent(live)) }
        }
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                // Si falla, «Estado» avisa de que nadie está midiendo.
                do {
                    var log = try AppMemoryLog(baseDir: defaultDataDir)
                    try log.add(readAppMemory())
                } catch { NSLog("Memoria de las apps: %@", describe(error)) }
                try? await Task.sleep(for: .seconds(AppMemoryLog.secondsBetweenSamples), tolerance: .seconds(30))
            }
        }
    }

    private func show(_ content: BarContent) {
        guard content != bar.content else { return }
        bar.content = content
        item.button?.toolTip = content.failures.isEmpty ? nil : content.failures.joined(separator: "\n")
    }

    @objc private func togglePanel() {
        guard let button = item.button, !popover.isShown else { return popover.close() }
        guard Date().timeIntervalSince(closedAt) > 0.3 else { return }
        let panel = NSHostingController(rootView: MenuPanel(live: live) { [weak self] in self?.openMacDiag() })
        // Solo su tamaño: el mínimo y el máximo obligaban a recalcular la disposición con cada lectura.
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Basta con la ventana del panel: activar la app entera lo cerraba en el primer clic.
        popover.contentViewController?.view.window?.makeKey()
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.close()
        }
    }

    /// Cerrado, el panel no existe: no se redibuja.
    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        outsideClicks.map(NSEvent.removeMonitor)
        outsideClicks = nil
        closedAt = Date()
    }

    /// MacDiag.app/Contents/Library/LoginItems/MacDiagBarra.app
    private func openMacDiag() {
        popover.close()
        let app = (0..<4).reduce(Bundle.main.bundleURL) { url, _ in url.deletingLastPathComponent() }
        NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, error in
            guard let error else { return }
            DispatchQueue.main.async { _ = NSAlert(error: error).runModal() }
        }
    }
}

/// Los iconos de la barra: no cambian, así que en su propia vista no se vuelven a dibujar con cada dato.
private final class BarIcons: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        for block in [BarView.memory, BarView.cpu, BarView.gpu] {
            guard let icon = block.icon else { continue }
            // Centrado en alto y encajado en el ancho.
            let height = block.iconWidth * icon.size.height / icon.size.width
            icon.draw(in: NSRect(x: block.x, y: bounds.midY - height / 2, width: block.iconWidth, height: height), from: .zero,
                      operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

private final class BarView: NSView {
    private static let mainFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    private static let secondFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)

    /// Un bloque: su icono y, a la derecha, el dato principal y debajo el secundario.
    struct Block {
        let icon: NSImage?
        let x, iconWidth: Double
        var textX: Double { x + iconWidth + 5 }
    }
    static let memory = Block(icon: icon("memorychip"), x: 3, iconWidth: 25)
    static let cpu = Block(icon: icon("cpu"), x: end(of: memory, "88,8 GB", "88,8 libre") + gap, iconWidth: 22)
    static let gpu = Block(icon: icon("square.grid.3x3"), x: end(of: cpu, "88 %", "88°") + gap, iconWidth: 20)
    private static let batteryX = end(of: gpu, "88 %", "88°") + gap
    static let width = batteryX + 28 + 2.5 + 3

    /// El mismo aire entre todos, contado desde textos de dos cifras: un «100 %» ocupa parte, sin tocar al siguiente.
    private static let gap = 12.0
    private static func end(of block: Block, _ main: String, _ second: String) -> Double {
        block.textX + max((main as NSString).size(withAttributes: [.font: mainFont]).width,
                          (second as NSString).size(withAttributes: [.font: secondFont]).width)
    }

    var content = BarContent() { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    /// Los clics son del botón.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        for (block, values) in [(Self.memory, content.memory), (Self.cpu, content.cpu), (Self.gpu, content.gpu)] {
            text(values.main, Self.mainFont, .labelColor, left: block.textX, middle: bounds.midY - 5)
            text(values.second, Self.secondFont, .labelColor.withAlphaComponent(0.8), left: block.textX, middle: bounds.midY + 5.5)
        }
        if let battery = content.battery { draw(battery, percent: content.batteryPercent, in: NSRect(x: Self.batteryX, y: bounds.midY - 8, width: 28, height: 16)) }
    }

    private static func icon(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 22, weight: .regular).applying(.init(paletteColors: [.labelColor])))
    }

    private func draw(_ battery: BarValues, percent: Double, in frame: NSRect) {
        let outline = NSColor.labelColor.withAlphaComponent(0.5)
        outline.set()
        let shell = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        shell.stroke()
        NSBezierPath(roundedRect: NSRect(x: frame.maxX + 1, y: frame.midY - 2.5, width: 1.5, height: 5), xRadius: 0.75, yRadius: 0.75).fill()
        var level = frame.insetBy(dx: 2, dy: 2)
        level.size.width *= percent / 100
        (percent <= 20 ? NSColor.systemRed : .systemGreen).setFill()
        NSBezierPath(roundedRect: level, xRadius: 3.5, yRadius: 3.5).fill()
        let label = NSAttributedString(string: battery.main + battery.second, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold),
            .foregroundColor: percent > 50 ? NSColor.black.withAlphaComponent(0.75) : .labelColor,
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
    }

    private func text(_ string: String, _ font: NSFont, _ color: NSColor, left: Double, middle: Double) {
        let label = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        label.draw(at: NSPoint(x: left, y: middle - label.size().height / 2))
    }
}

/// Las tarjetas de «Estado» en pequeño: solo lo que cambia a cada momento, sin informes.
private struct MenuPanel: View {
    let live: LiveReadings
    let openMacDiag: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: LiveCards.gap(false)) {
            LiveCards(live: live, detailed: false)
            Failures(live: live)
            HStack(spacing: LiveCards.gap(false)) {
                Button("Abrir MacDiag", action: openMacDiag).buttonStyle(PillButtonStyle(wide: true))
                Button("Salir") { NSApp.terminate(nil) }.buttonStyle(PillButtonStyle())
                    .help("Quita MacDiag de la barra de menús hasta el próximo inicio de sesión, si está activado")
            }
        }
        .padding(LiveCards.gap(false))
        .frame(width: 474)
    }
}

/// Si la barra se abre al iniciar sesión. Lo comparten el menú de MacDiag y «Estado».
@MainActor @Observable
final class MenuBarAtLogin {
    static let shared = MenuBarAtLogin()
    private let service = SMAppService.loginItem(identifier: menuBarIdentifier)
    private(set) var enabled = false

    private init() { refresh() }

    /// También se puede cambiar en Ajustes del Sistema.
    func refresh() { enabled = service.status == .enabled }

    /// Activarlo la muestra ya; desactivarlo la quita.
    func set(_ wanted: Bool) {
        do {
            if wanted { try service.register() } else {
                try service.unregister()
                running.forEach { $0.terminate() }
            }
        } catch { NSAlert(error: error).runModal() }
        refresh()
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        if enabled { Task { await openIfNeeded() } }
    }

    private var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: menuBarIdentifier)
    }

    /// macOS la abre al activarla, salvo que ya estuviera activada y se hubiera cerrado con «Salir».
    private func openIfNeeded() async {
        try? await Task.sleep(for: .seconds(2))
        guard running.isEmpty else { return }
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LoginItems/MacDiagBarra.app")
        do { _ = try await NSWorkspace.shared.openApplication(at: app, configuration: .init()) } catch {
            NSAlert(error: error).runModal()
        }
    }
}

struct MenuBarToggle: View {
    private let setting = MenuBarAtLogin.shared

    var body: some View {
        Toggle("Barra de menús al iniciar sesión", isOn: Binding { setting.enabled } set: { setting.set($0) })
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in setting.refresh() }
    }
}
