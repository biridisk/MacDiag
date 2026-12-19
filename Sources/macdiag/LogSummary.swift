import Foundation

// Registro unificado de las últimas 24 h, resumido por tipo de mensaje (veces y última aparición): macOS
// escribe decenas de mensajes NVMe de aspecto alarmante en cada reposo y una lista uno a uno sería ruido.

struct LogGroup: Encodable {
    let process: String
    let message: String
    let count: Int
    let first: Date
    let last: Date
    /// Por qué es ruido conocido (apéndice D); nil si no está en la lista: eso no lo convierte en fallo.
    let knownNoise: String?
}

struct LogSummary: Encodable {
    let hours: Int
    /// Lo que se ha buscado: fuera de este filtro, «0 mensajes» no dice nada.
    let predicate: String
    let messages: Int
    let unclassifiedMessages: Int
    let groups: [LogGroup]
}

/// Ruido conocido en macOS 15.8.3 sobre el M4 (apéndice D). Cada patrón es el mensaje completo, anclado,
/// con los valores observados: un código de estado distinto ya no coincide. Los de «arranque» se
/// comprobaron el 17-dic-2026: salen en cada arranque y solo ahí.
private let knownNoise: [(process: String, pattern: String, reason: String)] = [
    ("kernel", #"^AppleNVMe Assert failed: eccWidgetLLTShadow$"#, "cada entrada en reposo"),
    ("kernel", #"^AppleNVMe Assert failed: 0 == \(status\)$"#,
     "acompaña a eccWidgetLLTShadow y a las consultas de smartctl -a"),
    ("kernel", #"^IOReturn AppleANS2NVMeController::PowerStateAction\(unsigned long, unsigned long\)::\d+: failed with status - 0xe00002c9$"#,
     "cambios de estado de energía"),
    ("kernel", #"^virtual IOReturn IONVMeController::SendShutdownNotification\(bool\)::\d+:CC=0x46c001 timeout=35000$"#,
     "reposo"),
    ("kernel", #"^ErrorExit$"#, "reposo"),
    ("kernel", #"^void IONVMeController::HandleCompletionErrors\(AppleNVMeRequest \*, uint32_t\)::\d+:DWORD0=0x[0-9a-f]{8} DWORD10=0x000f0001 NVMeStatus=0x109$"#,
     "consulta rechazada de smartctl -a"),
    ("kernel", #"^void IONVMeController::HandleCompletionErrors\(AppleNVMeRequest \*, uint32_t\)::\d+:DWORD0=0x[0-9a-f]{8} DWORD10=0x00000000 NVMeStatus=0xc0$"#,
     "arranque (4 por arranque)"),
    ("kernel", #"^AppleNVMe Assert failed: \( isKeyUsed == true \)$"#, "arranque"),
    ("thermalmonitord", #"^Failed to read key lts-ctrl-die-count$"#, "estado LTS, periódico"),
    ("thermalmonitord", #"^Failed to read die count for registry$"#, "estado LTS, periódico"),
    ("thermalmonitord", #"^Failed to update the LTS State Common Struct from PMP$"#, "estado LTS, periódico"),
    ("thermalmonitord", #"^Failed to update! Cleaning up ltsStateData$"#, "estado LTS, periódico"),
    ("thermalmonitord", #"^(updatePersistenceLTSState: )?Failed to get updated LTS state$"#, "estado LTS, periódico"),
    ("thermalmonitord", #"^readNVRAM: Failed to read LTS State from NVRam$"#, "arranque"),
    ("thermalmonitord", #"^initializeLTSPersistence: Failed to update persistence files!$"#, "arranque"),
    ("thermalmonitord", #"^Failed to update LTS state in NVRAM$"#, "estado LTS (visto una vez, 6 min tras arrancar)"),
    ("thermalmonitord", #"^Write failed for key 'zE(AR|Cm|TC|TN|Wi)' \(0x0, 0x84\)$"#, "arranque"),
    ("thermalmonitord", #"^Failed to read from file /System/Volumes/Hardware/srvo/com\.apple\.cltm\.<uuid>\.plist\. err:Error Domain=NSCocoaErrorDomain Code=3840 "#,
     "arranque"),
]

/// Mensajes del kernel de IONVMeFamily y de thermalmonitord que hablan de errores o fallos.
private let predicate = """
    (process == "kernel" AND senderImagePath CONTAINS "IONVMeFamily" AND (eventMessage CONTAINS[c] "error" \
    OR eventMessage CONTAINS[c] "fail" OR eventMessage CONTAINS[c] "timeout" OR eventMessage CONTAINS[c] "assert")) \
    OR (process == "thermalmonitord" AND (eventMessage CONTAINS[c] "fail" OR eventMessage CONTAINS[c] "error"))
    """

private struct LogEntry: Decodable {
    let eventMessage: String?
    let processImagePath: String?
    let timestamp: String?
    /// Solo en la línea final de log show, la del recuento.
    let finished: Int?
}

/// Los mensajes se agrupan tal cual: sus códigos son los que distinguen el ruido de un fallo. Solo se
/// quitan los UUID, por privacidad.
private func normalize(_ message: String) -> String {
    message.replacingOccurrences(of: #"[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}"#, with: "<uuid>",
                                 options: .regularExpression)
}

func readLogSummary(identity: Identity, hours: Int = 24) throws -> LogSummary {
    let result = try run(["/usr/bin/log", "show", "--last", "\(hours)h", "--style", "ndjson",
                          "--predicate", predicate], timeout: 300)
    guard result.status == 0, result.stderr.isEmpty else {
        throw ProbeError("log show salió con \(result.status): \(result.stderr.prefix(200))")
    }
    let timestampFormat = DateFormatter()
    timestampFormat.locale = Locale(identifier: "en_US_POSIX")
    timestampFormat.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"

    struct Key: Hashable { let process: String; let message: String }
    var groups: [Key: (count: Int, first: Date, last: Date)] = [:]
    let decoder = JSONDecoder()
    for (index, line) in result.stdout.split(separator: UInt8(ascii: "\n")).enumerated() {
        guard let entry = try? decoder.decode(LogEntry.self, from: Data(line)) else {
            throw ProbeError("línea \(index + 1) del registro ilegible: \(String(decoding: line.prefix(100), as: UTF8.self))")
        }
        if entry.finished != nil { continue }
        guard let message = entry.eventMessage, let path = entry.processImagePath, let stamp = entry.timestamp,
              let date = timestampFormat.date(from: stamp) else {
            throw ProbeError("línea \(index + 1) del registro sin mensaje, sin proceso o con fecha ilegible")
        }
        let key = Key(process: URL(fileURLWithPath: path).lastPathComponent,
                      message: identity.redact(normalize(message)))
        let previous = groups[key]
        groups[key] = ((previous?.count ?? 0) + 1, min(previous?.first ?? date, date),
                       max(previous?.last ?? date, date))
    }

    let summary = groups.map { key, value in
        LogGroup(process: key.process,
                 message: key.message.count > 200 ? key.message.prefix(200) + "…" : key.message,
                 count: value.count, first: value.first, last: value.last,
                 knownNoise: knownNoise.first { noise in
                     noise.process == key.process
                         && key.message.range(of: noise.pattern, options: .regularExpression) != nil
                 }?.reason)
    }.sorted { ($0.count, $0.message) > ($1.count, $1.message) }

    return LogSummary(hours: hours,
                      predicate: predicate,
                      messages: summary.reduce(0) { $0 + $1.count },
                      unclassifiedMessages: summary.filter { $0.knownNoise == nil }.reduce(0) { $0 + $1.count },
                      groups: summary)
}
