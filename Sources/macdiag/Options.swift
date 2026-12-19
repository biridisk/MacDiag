import Foundation

// Las opciones de la línea de órdenes y qué combinaciones valen.

let usage = """
    Uso: macdiag [--dir RUTA] [--informe] [--leer-informes]
           | [--dir RUTA] [--si] (--estres [S] [--admin] | --memoria [S] | --ssd | --ane [S] | --estabilidad [MIN])
      --dir RUTA        carpeta donde se crean resultados/ y evidencia/ (por defecto, la de la app:
                        ~/Library/Application Support/MacDiag)
      --informe         tras la instantánea, escribe el diagnóstico en resultados/informe-<fecha>.md y .json,
                        con las reglas aplicadas a la instantánea y a las pruebas anteriores de resultados/
      --leer-informes   lee el contenido de los panics y apagados archivados en evidencia/ (con permiso)
      --estres [S]      CPU y GPU por separado y a la vez: S segundos con todo a la vez (30–600, por defecto 300)
                        más 6 min 30 s de pasos fijos
      --memoria [S]     escribe y relee la mitad de la memoria libre S segundos (30–600, por defecto 120)
      --ssd             escribe, relee y borra un archivo temporal de 1 GB, con el SMART antes y después (unos 15 s)
      --estabilidad [M] ciclos de CPU, GPU, ANE y memoria durante M minutos (10–120, por defecto 30)
      --si              no pregunta antes de empezar una prueba (la app pregunta con su botón)
      --admin           con --estres, pide la contraseña con el diálogo de administrador de macOS en vez de
                        «sudo -v» (para la app, que no tiene terminal)
      --ane [S]         repite un modelo de Core ML S segundos y compara los resultados (30–600, por defecto 60)
    Las pruebas necesitan el cargador, la batería al 50 % o más y la compilación optimizada. Solo --estres usa sudo.
    Antes de --estres, ejecuta «sudo -v» en la misma terminal: sin permiso, la prueba no empieza.
    Ctrl-C, SIGTERM o cerrar la app paran la prueba y guardan lo hecho; una segunda señal sale sin guardar.
    Salida: 0 bien, 1 errores o problemas, 2 uso, 3 no empezó, 4 parada por seguridad, 130 cancelada.
    """

struct Options {
    var baseDir = defaultDataDir
    var readReports = false
    var writeReport = false
    var assumeYes = false
    var admin = false
    var help = false
    /// La prueba pedida y su duración (0 si no la tiene); nil para la instantánea.
    var test: (kind: TestKind, duration: Int)?

    /// nil si las opciones no valen.
    init?(_ arguments: some Sequence<String>) {
        var args = Array(arguments)[...]
        while let arg = args.popFirst() {
            switch arg {
            case "--dir":
                guard let path = args.popFirst() else { return nil }
                baseDir = URL(fileURLWithPath: path)
            case "--leer-informes": readReports = true
            case "--informe": writeReport = true
            case "--si": assumeYes = true
            case "--admin": admin = true
            case "-h", "--help": help = true
            default:
                guard arg.hasPrefix("--"), let kind = TestKind(rawValue: String(arg.dropFirst(2))), test == nil else {
                    return nil
                }
                var duration = kind.duration?.fallback ?? 0
                if let range = kind.duration?.range, let value = args.first.flatMap({ Int($0) }) {
                    guard range.contains(value) else { return nil }
                    duration = value
                    args.removeFirst()
                }
                test = (kind, duration)
            }
        }
        let valid = test == nil ? !assumeYes && !admin : !readReports && !writeReport
        // powermetrics solo se usa en el estrés.
        guard valid, !admin || test?.kind == .stress else { return nil }
    }
}
