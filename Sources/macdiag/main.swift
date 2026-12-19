import Foundation

// macdiag: diagnóstico de solo lectura del SoC. Sin prueba, una instantánea en JSON y el archivo local de informes de
// fallo; con una prueba, la ejecuta. Escribe solo en <dir>/resultados y <dir>/evidencia, y la prueba del ANE, en la
// carpeta temporal (lo borra al acabar).

// Abierta como app (MacDiag.app, sin argumentos) muestra la ventana, que lanza las pruebas con este mismo ejecutable.
// Dentro lleva otra app, MacDiagBarra.app: este mismo ejecutable en la barra de menús.

if Bundle.main.bundleIdentifier == menuBarIdentifier { MainActor.assumeIsolated { runMenuBar() } }
if Bundle.main.bundleIdentifier != nil, CommandLine.arguments.count == 1 {
    MacDiagApp.main()
}

// La app lee la salida por una tubería: línea a línea, y sin morir si la app ya no está.
setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

guard let options = Options(CommandLine.arguments.dropFirst()) else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(ExitCode.usage.rawValue)
}
if options.help {
    print(usage)
    exit(ExitCode.ok.rawValue)
}

let identity = Identity.current()
let code: ExitCode
if let (kind, duration) = options.test {
    let context = TestContext(baseDir: options.baseDir, identity: identity, assumeYes: options.assumeYes)
    code = runTest(kind, context) { session in
        switch kind {
        case .stress: try stressTest(session, fullLoadSeconds: duration, admin: options.admin)
        case .memory: try memoryTest(session, seconds: duration)
        case .ssd: try ssdTest(session)
        case .ane: try aneTest(session, seconds: duration)
        case .stability: try stabilityTest(session, minutes: duration)
        }
    }
} else {
    code = takeSnapshot(options, identity: identity)
}
exit(code.rawValue)
