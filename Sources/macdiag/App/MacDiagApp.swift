import SwiftUI

// La ventana de MacDiag: lanza las pruebas, muestra su salida en vivo, el informe y las gráficas de resultados/.

struct MacDiagApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("MacDiag", id: "principal") {
            MainView(runner: delegate.runner)
                .frame(minWidth: 860, minHeight: 560)
        }
        .defaultSize(width: 1040, height: 860)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { CommandGroup(after: .appInfo) { MenuBarToggle() } }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let runner = TestRunner()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Con una prueba en marcha pregunta, la para y espera a que guarde. Si aun así la app muriera, el proceso de la
    /// prueba se para solo.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard runner.isRunning else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Hay una prueba en marcha"
        alert.informativeText = "Si sales, se para y se guarda lo hecho hasta ahora."
        alert.addButton(withTitle: "Parar y salir")
        alert.addButton(withTitle: "Seguir con la prueba")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        guard runner.isRunning else { return .terminateNow }
        runner.onFinish = { sender.reply(toApplicationShouldTerminate: true) }
        // Si ya se estaba parando, otra señal la cerraría sin guardar.
        if !runner.stopping { runner.stop() }
        return .terminateLater
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case status = "Estado", tests = "Pruebas", results = "Resultados"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .tests: "stethoscope"
        case .status: "laptopcomputer"
        case .results: "chart.xyaxis.line"
        }
    }
}

private struct MainView: View {
    let runner: TestRunner
    @State private var page = Page.status
    /// Aquí y no en «Estado»: al volver a la página, los lectores siguen hechos.
    @State private var live = LiveReadings(detailed: true) { NSApp.occlusionState.contains(.visible) }

    var body: some View {
        Group {
            switch page {
            case .tests: TestsView(runner: runner) { page = .results }
            case .status: StatusView(runner: runner, live: live)
            case .results: ResultsView(runner: runner)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Pills(options: Page.allCases, selection: $page, shortcuts: true) {
                    Label($0.rawValue, systemImage: $0.symbol).labelStyle(.titleAndIcon).padding(.horizontal, 5)
                }
            }
        }
        .navigationTitle("MacDiag")
    }
}
