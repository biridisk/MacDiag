import Foundation

// Los indicadores SMART en claro: los comparten los datos en vivo y el hallazgo del informe.

/// Bits del aviso crítico de NVMe.
private let criticalWarnings: [(bit: Int64, meaning: String)] = [
    (0, "reserva por debajo de su umbral"),
    (1, "temperatura fuera de rango"),
    (2, "fiabilidad degradada por errores"),
    (3, "disco en modo de solo lectura"),
    (4, "fallo del respaldo de la memoria volátil"),
    (5, "región de memoria persistente en modo de solo lectura"),
]

/// Un «data unit» de NVMe son 512 000 bytes.
func terabytes(_ dataUnits: Int64) -> String { num(Double(dataUnits) * 512_000 / 1e12, 2) + " TB" }

extension SSD {
    /// Sin estos valores no se puede dar la salud por buena.
    var missingKeys: [String] {
        ["media_errors", "critical_warning", "available_spare", "available_spare_threshold"].filter { health[$0] == nil }
    }

    var healthGroup: IndicatorGroup {
        let warning = health["critical_warning"]
        let known = criticalWarnings.filter { (warning ?? 0) & (1 << $0.bit) != 0 }.map(\.meaning)
        let warnings = known.isEmpty && (warning ?? 0) != 0 ? ["código \(warning ?? 0)"] : known
        let spare = health["available_spare"], threshold = health["available_spare_threshold"]
        var spareProblem: String?
        if let spare, let threshold, spare < threshold {
            spareProblem = "reserva al \(spare) %, por debajo de su umbral (\(threshold) %)"
        }
        let errors = health["media_errors"]
        let overall = smartctlWarnings + (smartPassed ? [] : ["smartctl no da el SMART por bueno"])
        let indicators = [
            Indicator(name: "Vida usada", value: health["percentage_used"].map { "\($0) %" },
                           note: "Desgaste estimado por el disco. Puede pasar del 100 %."),
            Indicator(name: "Reserva disponible", value: spare.map { "\($0) %" },
                           note: "Bloques de repuesto. Umbral de aviso: \(threshold.map { "\($0) %" } ?? "sin dato").",
                           problem: spareProblem),
            Indicator(name: "Aviso crítico",
                           value: warning.map { _ in warnings.isEmpty ? "Ninguno" : warnings.joined(separator: ", ") },
                           note: "Alarmas del propio disco.",
                           problem: warnings.isEmpty ? nil : "aviso crítico: \(warnings.joined(separator: ", "))"),
            Indicator(name: "Errores de datos", value: errors.map(grouped),
                           note: "Datos que el disco no pudo leer o guardar bien.",
                           problem: errors.flatMap { $0 > 0 ? "\($0) errores de datos" : nil }),
            Indicator(name: "Entradas del registro de errores", value: health["num_err_log_entries"].map(grouped),
                           note: "Incluye órdenes rechazadas; por sí solo no indica un fallo."),
            Indicator(name: "Temperatura", value: health["temperature"].map { "\($0) °C" }, note: "Ahora mismo."),
        ]
        let healthy = overall.isEmpty && indicators.allSatisfy { $0.problem == nil }
        let verdict = Indicator(name: "Salud (SMART)",
                                value: !healthy ? "Con avisos" : missingKeys.isEmpty ? "Correcta" : "Faltan datos",
                                note: "Resume los valores de abajo y lo que dice el propio disco.",
                                problem: overall.isEmpty ? nil : overall.joined(separator: "; "))
        return IndicatorGroup(title: "Salud (SMART)", indicators: [verdict] + indicators)
    }

    var usageGroup: IndicatorGroup {
        IndicatorGroup(title: "Uso", indicators: [
            Indicator(name: "Datos escritos", value: health["data_units_written"].map(terabytes),
                           note: "Total desde que se estrenó. Es lo que desgasta el disco."),
            Indicator(name: "Datos leídos", value: health["data_units_read"].map(terabytes), note: "Total."),
            Indicator(name: "Órdenes de escritura", value: health["host_writes"].map(grouped), note: "Total."),
            Indicator(name: "Órdenes de lectura", value: health["host_reads"].map(grouped), note: "Total."),
            Indicator(name: "Horas encendido", value: health["power_on_hours"].map(grouped),
                           note: "Según el disco. Puede no contar el tiempo en reposo."),
            Indicator(name: "Encendidos", value: health["power_cycles"].map(grouped), note: "Ciclos de encendido del disco."),
            Indicator(name: "Apagados bruscos", value: health["unsafe_shutdowns"].map(grouped),
                           note: "Cortes de corriente sin aviso previo al disco."),
            Indicator(name: "Tiempo ocupado", value: health["controller_busy_time"].map { "\(grouped($0)) min" },
                           note: "Según el disco. Un 0 puede indicar que no lo cuenta."),
            Indicator(name: "Modelo", value: model),
            Indicator(name: "Firmware", value: firmware),
        ])
    }
}
