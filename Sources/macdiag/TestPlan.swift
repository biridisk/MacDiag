import Foundation

// Qué hace exactamente cada prueba. Es la única descripción: la enseñan la app antes de empezar y la terminal, y los
// pasos y duraciones salen de los mismos planes que se ejecutan.

extension TestKind {
    var title: String {
        switch self {
        case .stress: "Estrés de CPU y GPU"
        case .memory: "Memoria"
        case .ssd: "SSD"
        case .ane: "Neural Engine"
        case .stability: "Estabilidad"
        }
    }

    /// En una línea, para la lista de pruebas.
    var summary: String {
        switch self {
        case .stress: "CPU y GPU al máximo: cálculos, potencia y temperatura. Pide la contraseña."
        case .memory: "Escribe y relee la mitad de la memoria libre."
        case .ssd: "Comprueba la escritura, la lectura y la velocidad del disco."
        case .ane: "Comprueba que repite siempre el mismo resultado."
        case .stability: "Ciclos largos de todo el chip, en busca de fallos intermitentes."
        }
    }

    /// Lo que dura entera, en segundos, sin contar la preparación. `duration`, en la unidad de `self.duration`.
    func totalSeconds(_ duration: Int) -> Int {
        switch self {
        case .stress: stressPlan(fullLoadSeconds: duration).map(\.seconds).reduce(0, +)
        case .stability: duration * 60
        case .ssd: 15
        case .memory, .ane: duration
        }
    }

    /// Los pasos con su duración, cada pausa junto a su paso. Vacío si la prueba es un solo paso.
    func steps(_ duration: Int) -> [(name: String, time: String)] {
        let plan: [Step] = switch self {
        case .stress: stressPlan(fullLoadSeconds: duration)
        case .stability: stabilityCycle
        case .memory, .ssd, .ane: []
        }
        var rows: [(name: String, time: String)] = []
        for step in plan {
            if stepLabel(step.name) == "Pausa", let last = rows.popLast() {
                rows.append((last.name, "\(last.time) + \(clock(step.seconds)) de pausa"))
            } else {
                rows.append((stepLabel(step.name), clock(step.seconds)))
            }
        }
        return rows
    }

    var stepsTitle: String {
        self == .stability ? "Ciclo que se repite (\(clock(stabilityCycle.map(\.seconds).reduce(0, +))))" : "Pasos"
    }

    /// Qué hace y qué conviene saber, en frases de una línea.
    var facts: [String] {
        switch self {
        case .stress: ["Comprueba cada cálculo", "Mide potencia, temperatura y presión térmica",
                       "Pide la contraseña para leer la potencia", "La pantalla puede ir a tirones"]
        case .memory: ["Escribe, relee y cuenta errores", "Usa la mitad de la memoria libre, no toda"]
        case .ssd: ["Escribe 1 GB, lo relee y lo borra", "Hace lecturas sueltas durante 10 s", "Comprueba los datos y mide la velocidad",
                    "Lee el SMART antes y después", "Necesita 20 GB libres"]
        case .ane: ["Repite un modelo de Core ML", "Comprueba que el resultado es siempre idéntico",
                    "Dice si corrió en el Neural Engine"]
        case .stability: ["Comprueba cada cálculo", "Usa un cuarto de la memoria libre",
                          "Al acabar busca fallos nuevos de macOS", "Puedes usar el Mac para cosas ligeras"]
        }
    }

    /// Lo que la para sola.
    var stops: [String] {
        ["Un núcleo llega a \(num(coreLimitC)) °C o macOS avisa de calor serio", "Se pierde la lectura de la temperatura",
         "Desconectas el cargador o la batería baja del 50 %", "El Mac se duerme"]
            + (self == .stress ? ["La presión térmica pasa de «Heavy» o se pierde su lectura"] : [])
            + (watchesMemory ? ["Falta memoria"] : [])
            + ([.stress, .ane, .stability].contains(self) ? ["Hay un error de cálculo"] : [])
    }

    /// Lo mismo que enseña la app, en texto.
    func explanation(_ duration: Int) -> String {
        var text = ["\(title) · \(clock(totalSeconds(duration)))"]
        let steps = steps(duration)
        if !steps.isEmpty { text += ["", stepsTitle] + steps.map { "  \($0.name.padded(22))\($0.time)" } }
        text += ["", "Qué hace"] + facts.map { "  • \($0)" }
        text += ["", "Se para sola si"] + stops.map { "  • \($0)" }
        return text.joined(separator: "\n") + "\n"
    }
}

/// Abre la línea que anuncia un paso; la app la busca para decir qué se está haciendo.
let stepMark = "▸ "

/// El nombre de un paso para leerlo. La estabilidad numera los ciclos: «3·gpu».
func stepLabel(_ step: String) -> String {
    let names = ["nucleos_e": "Núcleos E", "nucleos_p": "Núcleos P", "gpu": "GPU", "cpu": "CPU (núcleos E y P)",
                 "ane": "Neural Engine", "todo": "Todo a la vez", "memoria": "Memoria", "reposo": "Reposo",
                 "enfriamiento": "Enfriamiento", "escritura": "Escritura", "lectura": "Lectura",
                 "aleatoria": "Lecturas sueltas"]
    let base = String(step.split(separator: "·").last ?? "")
    return names[base] ?? (base.hasPrefix("pausa") ? "Pausa" : base)
}

/// Segundos como «7 min 30 s».
func clock(_ seconds: Int) -> String {
    let parts = [seconds >= 60 ? "\(seconds / 60) min" : nil, seconds % 60 > 0 || seconds < 60 ? "\(seconds % 60) s" : nil]
    return parts.compactMap { $0 }.joined(separator: " ")
}
